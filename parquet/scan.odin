package parquet

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Demand-driven column-pruned `scan` / `scan_with_stats`, RowGroup min/max statistics pushdown
// (`scan_filtered`), and parallel RowGroup scans via `opts.runner` (`tape.fan_each`).

Scan_Stats :: struct {
	row_groups_total:           int,
	row_groups_read:            int,
	row_groups_skipped:         int,
	columns_total:              int,
	columns_read:               int,
	rows_total:                 i64,
	rows_scanned:               i64,
	rows_returned:              i64,
	compressed_bytes_read:      u64,
	uncompressed_bytes_decoded: u64,
}

// Predicate pushdown operators evaluated against Parquet `RowGroup` `ColumnMetaData.statistics`.
Stat_Op :: enum u8 {
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Is_Null,
	Is_Not_Null,
}

Stat_Value :: union {
	i64,
	u64,
	f64,
	bool,
	string,
}

Stat_Pred :: struct {
	column: string,
	op:     Stat_Op,
	value:  Stat_Value,
}

// Conjunctive (`AND`) predicate filter for `scan_filtered`.
// When `filter_rows` is true, individual rows inside surviving row groups are also filtered exactly;
// when false, pure zone-map row-group pruning returns all rows of every non-disjoint row group.
Stat_Filter :: struct {
	preds:       []Stat_Pred,
	filter_rows: bool,
}

// ============================================================================
// Row-Group Statistics Pushdown Evaluator
// ============================================================================

// Returns false iff `rg`'s column statistics mathematically prove NO row in `rg` can satisfy `filter`.
@(require_results)
row_group_may_match :: proc "contextless" (rg: ^Row_Group, cols: []Schema_Element, filter: ^Stat_Filter, dups := tape.Duplicates.First) -> bool {
	if filter == nil || len(filter.preds) == 0 {
		return true
	}
	if rg.num_rows == 0 {
		return false
	}
	for pred in filter.preds {
		ci := -1
		for &se, i in cols {
			if elem_name_equals(&se, pred.column) {
				ci = i
				if dups == .First { break }
			}
		}
		if ci < 0 || ci >= len(rg.columns) {
			if pred.op == .Is_Null {
				continue
			}
			return false
		}
		cc := &rg.columns[ci]
		if !cc.has_meta || !cc.meta_data.has_statistics {
			continue
		}
		if !column_stats_may_match(&cols[ci], &cc.meta_data.statistics, rg.num_rows, pred) {
			return false
		}
	}
	return true
}

@(private, require_results)
column_stats_may_match :: proc "contextless" (se: ^Schema_Element, st: ^Statistics, num_rows: i64, pred: Stat_Pred) -> bool {
	all_null := st.has_null_count && st.null_count >= num_rows
	no_nulls := st.has_null_count && st.null_count == 0
	if pred.op == .Is_Null {
		return !no_nulls
	}
	if pred.op == .Is_Not_Null {
		return !all_null
	}
	if all_null {
		return false
	}
	if !st.has_min || !st.has_max {
		return true
	}
	// Formatted logical types (Date/Time/Timestamp/Decimal) are formatted into strings/decimal text;
	// stay conservative unless comparing raw numeric/string physical values.
	if needs_logical_int_format(se) || is_decimal_col(se) || is_uuid_col(se) {
		return true
	}

	#partial switch se.phys_type {
	case .Int32:
		if len(st.min_value) < 4 || len(st.max_value) < 4 { return true }
		if is_unsigned_column(se) {
			if st.is_legacy { return true }
			mn := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(st.min_value)))))
			mx := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(st.max_value)))))
			return eval_range_u64(mn, mx, no_nulls, pred.op, pred.value)
		}
		mn := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(st.min_value)))))
		mx := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(st.max_value)))))
		return eval_range_i64(mn, mx, no_nulls, pred.op, pred.value)
	case .Int64:
		if len(st.min_value) < 8 || len(st.max_value) < 8 { return true }
		if is_unsigned_column(se) {
			if st.is_legacy { return true }
			mn := u64(intrinsics.unaligned_load((^u64le)(raw_data(st.min_value))))
			mx := u64(intrinsics.unaligned_load((^u64le)(raw_data(st.max_value))))
			return eval_range_u64(mn, mx, no_nulls, pred.op, pred.value)
		}
		mn := i64(intrinsics.unaligned_load((^i64le)(raw_data(st.min_value))))
		mx := i64(intrinsics.unaligned_load((^i64le)(raw_data(st.max_value))))
		return eval_range_i64(mn, mx, no_nulls, pred.op, pred.value)
	case .Float:
		if st.is_legacy { return true }
		if len(st.min_value) < 4 || len(st.max_value) < 4 { return true }
		mn := f64(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(st.min_value)))))
		mx := f64(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(st.max_value)))))
		return eval_range_f64(mn, mx, no_nulls, pred.op, pred.value)
	case .Double:
		if st.is_legacy { return true }
		if len(st.min_value) < 8 || len(st.max_value) < 8 { return true }
		mn := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(st.min_value))))
		mx := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(st.max_value))))
		return eval_range_f64(mn, mx, no_nulls, pred.op, pred.value)
	case .Boolean:
		if len(st.min_value) < 1 || len(st.max_value) < 1 { return true }
		mn := i64(1 if st.min_value[0] != 0 else 0)
		mx := i64(1 if st.max_value[0] != 0 else 0)
		if bv, ok := pred.value.(bool); ok {
			return eval_range_i64(mn, mx, no_nulls, pred.op, i64(1 if bv else 0))
		}
		return true
	case .Byte_Array:
		if st.is_legacy { return true }
		sv, ok := pred.value.(string)
		if !ok { return true }
		mn := string(st.min_value)
		mx := string(st.max_value)
		#partial switch pred.op {
		case .Eq: return sv >= mn && sv <= mx
		case .Ne: return !(no_nulls && mn == mx && mn == sv)
		case .Lt: return mn < sv
		case .Le: return mn <= sv
		case .Gt: return mx > sv
		case .Ge: return mx >= sv
		}
	}
	return true
}

@(private, require_results)
eval_range_i64 :: proc "contextless" (mn, mx: i64, no_nulls: bool, op: Stat_Op, val: Stat_Value) -> bool {
	v: i64
	#partial switch x in val {
	case i64: v = x
	case u64:
		if x > u64(max(i64)) {
			#partial switch op {
			case .Eq, .Gt, .Ge: return false
			case .Ne, .Lt, .Le: return true
			}
		}
		v = i64(x)
	case f64:
		return eval_range_f64(f64(mn), f64(mx), no_nulls, op, val)
	case:
		return true
	}
	#partial switch op {
	case .Eq: return v >= mn && v <= mx
	case .Ne: return !(no_nulls && mn == mx && mn == v)
	case .Lt: return mn < v
	case .Le: return mn <= v
	case .Gt: return mx > v
	case .Ge: return mx >= v
	}
	return true
}

@(private, require_results)
eval_range_u64 :: proc "contextless" (mn, mx: u64, no_nulls: bool, op: Stat_Op, val: Stat_Value) -> bool {
	v: u64
	#partial switch x in val {
	case u64: v = x
	case i64:
		if x < 0 {
			#partial switch op {
			case .Eq, .Lt, .Le: return false
			case .Ne, .Gt, .Ge: return true
			}
		}
		v = u64(x)
	case f64:
		return eval_range_f64(f64(mn), f64(mx), no_nulls, op, val)
	case:
		return true
	}
	#partial switch op {
	case .Eq: return v >= mn && v <= mx
	case .Ne: return !(no_nulls && mn == mx && mn == v)
	case .Lt: return mn < v
	case .Le: return mn <= v
	case .Gt: return mx > v
	case .Ge: return mx >= v
	}
	return true
}

@(private, require_results)
eval_range_f64 :: proc "contextless" (mn, mx: f64, no_nulls: bool, op: Stat_Op, val: Stat_Value) -> bool {
	if math.is_nan(mn) || math.is_nan(mx) {
		return true
	}
	v: f64
	#partial switch x in val {
	case f64: v = x
	case i64: v = f64(x)
	case u64: v = f64(x)
	case:     return true
	}
	if math.is_nan(v) {
		return true
	}
	#partial switch op {
	case .Eq: return v >= mn && v <= mx
	case .Ne: return true // Parquet float/double min/max ignore NaN rows, which satisfy `NaN != v`.
	case .Lt: return mn < v
	case .Le: return mn <= v
	case .Gt: return mx > v
	case .Ge: return mx >= v
	}
	return true
}

@(private, require_results)
row_cell_matches_pred :: proc "contextless" (slab: []u8, cell: tape.Node, pred: Stat_Pred) -> bool {
	if pred.op == .Is_Null { return cell.kind == .Null }
	if pred.op == .Is_Not_Null { return cell.kind != .Null }
	if cell.kind == .Null { return false }

	#partial switch cell.kind {
	case .True, .False:
		bv, ok := pred.value.(bool)
		if !ok { return false }
		a := cell.kind == .True
		#partial switch pred.op {
		case .Eq: return a == bv
		case .Ne: return a != bv
		case .Lt: return !a && bv
		case .Le: return !a || bv
		case .Gt: return a && !bv
		case .Ge: return a || !bv
		}
	case .Number:
		num := number_value(slab, cell)
		switch num.kind {
		case .Int:
			ai := i64(num.bits)
			#partial switch pv in pred.value {
			case i64:
				#partial switch pred.op {
				case .Eq: return ai == pv
				case .Ne: return ai != pv
				case .Lt: return ai < pv
				case .Le: return ai <= pv
				case .Gt: return ai > pv
				case .Ge: return ai >= pv
				}
			case u64:
				if ai < 0 { return pred.op == .Ne || pred.op == .Lt || pred.op == .Le }
				au := u64(ai)
				#partial switch pred.op {
				case .Eq: return au == pv
				case .Ne: return au != pv
				case .Lt: return au < pv
				case .Le: return au <= pv
				case .Gt: return au > pv
				case .Ge: return au >= pv
				}
			case f64:
				af := f64(ai)
				#partial switch pred.op {
				case .Eq: return af == pv
				case .Ne: return af != pv
				case .Lt: return af < pv
				case .Le: return af <= pv
				case .Gt: return af > pv
				case .Ge: return af >= pv
				}
			}
		case .Uint:
			au := num.bits
			#partial switch pv in pred.value {
			case u64:
				#partial switch pred.op {
				case .Eq: return au == pv
				case .Ne: return au != pv
				case .Lt: return au < pv
				case .Le: return au <= pv
				case .Gt: return au > pv
				case .Ge: return au >= pv
				}
			case i64:
				if pv < 0 { return pred.op == .Ne || pred.op == .Gt || pred.op == .Ge }
				pu := u64(pv)
				#partial switch pred.op {
				case .Eq: return au == pu
				case .Ne: return au != pu
				case .Lt: return au < pu
				case .Le: return au <= pu
				case .Gt: return au > pu
				case .Ge: return au >= pu
				}
			case f64:
				af := f64(au)
				#partial switch pred.op {
				case .Eq: return af == pv
				case .Ne: return af != pv
				case .Lt: return af < pv
				case .Le: return af <= pv
				case .Gt: return af > pv
				case .Ge: return af >= pv
				}
			}
		case .Float:
			af := transmute(f64)num.bits
			pf: f64
			#partial switch pv in pred.value {
			case f64: pf = pv
			case i64: pf = f64(pv)
			case u64: pf = f64(pv)
			case:     return false
			}
			#partial switch pred.op {
			case .Eq: return af == pf
			case .Ne: return af != pf
			case .Lt: return af < pf
			case .Le: return af <= pf
			case .Gt: return af > pf
			case .Ge: return af >= pf
			}
		case .Wide:
			return false
		}
	case .String, .Bytes:
		sv, ok := pred.value.(string)
		if !ok { return false }
		a := string(slab[cell.lo:][:cell.n])
		#partial switch pred.op {
		case .Eq: return a == sv
		case .Ne: return a != sv
		case .Lt: return a < sv
		case .Le: return a <= sv
		case .Gt: return a > sv
		case .Ge: return a >= sv
		}
	}
	return false
}

// ============================================================================
// Column-Pruned `scan` & Statistics-Pushdown `scan_filtered` (Serial + Parallel)
// ============================================================================

@(private)
Demand_Plan :: struct {
	all_cols: bool,
	all_rows: bool,
	row_lo:   i64,
	row_hi:   i64,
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

// Demand-driven column-pruned scan WITH RowGroup min/max/null_count statistics pushdown
// and automatic multi-threaded RowGroup decoding when `opts.runner` is supplied.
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
	if filter != nil && len(filter.preds) > 0 {
		pc, pcerr := make([]int, len(filter.preds), allocator)
		if pcerr != nil { return {}, pcerr }
		pred_cols = pc
		for pred, pi in filter.preds {
			found := -1
			for &se, ci in cols {
				if elem_name_equals(&se, pred.column) {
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
		if in_range && row_group_may_match(&rg, cols, filter, dups) {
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

	Decoded_RG :: struct {
		rgi:      int,
		start:    i64,
		num_rows: int,
		cols:     [][]tape.Node,
		row_mask: []bool,
		kept_n:   int,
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

	// Enforce cumulative memory and node budgets across ALL selected RowGroups & columns BEFORE allocating decode buffers.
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
	has_row_filter := filter != nil && filter.filter_rows && len(filter.preds) > 0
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

	use_parallel := opts.runner != nil && opts.runner.threads > 0 && rgs_read >= 2 && opts.budget.steps == 0
	if use_parallel {
		// Parallel RowGroup decode: each worker writes its own slab + decoded columns + row_mask,
		// then slabs are merged in exact RowGroup order for bit-for-bit parity with serial scan.
		Par_RG_Out :: struct {
			slab:      []u8,
			stats:     Scan_Stats,
			tolerated: bool,
			err:       tape.Error,
		}
		par_outs, poerr := make([]Par_RG_Out, rgs_read, allocator)
		if poerr != nil { return {}, poerr }
		defer {
			for &po in par_outs {
				if raw_data(po.slab) != nil { free(raw_data(po.slab), allocator) }
			}
			delete(par_outs, allocator)
		}

		Scan_Par_Ctx :: struct {
			src:         []u8,
			meta:        ^File_Meta_Data,
			tree:        ^Schema_Tree,
			cols:        []Schema_Element,
			decode_cols: []bool,
			sel_rgs:     []int,
			rg_starts:   []i64,
			plan:        Demand_Plan,
			filter:      ^Stat_Filter,
			pred_cols:   []int,
			decoded_rgs: []Decoded_RG,
			outs:        []Par_RG_Out,
			budget:      tape.Budget,
			lax_utf8:    bool,
			allocator:   runtime.Allocator,
		}
		locked: hook.Locked_Allocator
		hook.locked_allocator_init(&locked, allocator)
		w_alloc := hook.locked_allocator(&locked)

		sctx := Scan_Par_Ctx{
			src         = src,
			meta        = &meta,
			tree        = &tree,
			cols        = cols,
			decode_cols = decode_cols,
			sel_rgs     = sel_rg_indices[:],
			rg_starts   = rg_starts,
			plan        = plan,
			filter      = filter,
			pred_cols   = pred_cols,
			decoded_rgs = decoded_rgs,
			outs        = par_outs,
			budget      = opts.budget,
			lax_utf8    = lax_utf8,
			allocator   = w_alloc,
		}

		scan_worker :: proc(raw_ctx: rawptr, slot: int) {
			c := (^Scan_Par_Ctx)(raw_ctx)
			po := &c.outs[slot]
			rgi := c.sel_rgs[slot]
			rg := &c.meta.row_groups[rgi]
			ncols := len(c.cols)
			rg_rows := int(rg.num_rows)
			po.stats.rows_scanned = rg.num_rows

			col_slices, cserr := make([][]tape.Node, ncols, c.allocator)
			if cserr != nil { po.err = cserr; return }
			drg := &c.decoded_rgs[slot]
			drg^ = {rgi = rgi, start = c.rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

			slab := make([dynamic]u8, c.allocator)
			defer delete(slab)
			decomp_buf := make([dynamic]u8, c.allocator)
			defer delete(decomp_buf)
			def_buf := make([dynamic]u32, c.allocator)
			defer delete(def_buf)
			rep_buf := make([dynamic]u32, c.allocator)
			defer delete(rep_buf)
			idx_buf := make([dynamic]u32, c.allocator)
			defer delete(idx_buf)
			zdec: zstd.Decoder
			defer zstd.decoder_destroy(&zdec)

			tol := false
			steps := u64(0)
			mem_limit := effective_decomp_limit(c.budget)
			for &lf, ci in c.tree.leaves {
				if !c.decode_cols[ci] { continue }
				if u64(rg_rows) > mem_limit / size_of(tape.Node) {
					po.err = tape.Exceeded{at = 0, kind = .Memory}
					return
				}
				cnodes, cnerr := make([]tape.Node, rg_rows, c.allocator)
				if cnerr != nil { po.err = cnerr; return }
				drg.cols[ci] = cnodes
				if derr := decode_chunk_pages(
					c.src,
					lf.elem,
					&rg.columns[ci],
					lf.max_def,
					lf.max_rep,
					rg_rows,
					&slab,
					cnodes,
					nil,
					nil,
					c.lax_utf8,
					&tol,
					c.budget,
					&steps,
					&decomp_buf,
					&def_buf,
					&rep_buf,
					&idx_buf,
					&po.stats,
					c.allocator,
					&zdec,
				); derr != nil {
					po.err = derr
					return
				}
			}

			r_lo := int(max(c.plan.row_lo - drg.start, 0))
			r_hi := int(min(c.plan.row_hi - drg.start, i64(rg_rows)))
			if c.filter != nil && c.filter.filter_rows && len(c.filter.preds) > 0 {
				rmask, rmerr := make([]bool, rg_rows, c.allocator)
				if rmerr != nil { po.err = rmerr; return }
				drg.row_mask = rmask
				kept := 0
				for r := r_lo; r < r_hi; r += 1 {
					match := true
					for pred, pi in c.filter.preds {
						pci := c.pred_cols[pi]
						if pci < 0 || drg.cols[pci] == nil {
							if pred.op != .Is_Null { match = false; break }
							continue
						}
						if !row_cell_matches_pred(slab[:], drg.cols[pci][r], pred) {
							match = false
							break
						}
					}
					if match {
						rmask[r] = true
						kept += 1
					}
				}
				drg.kept_n = kept
			} else {
				drg.kept_n = max(r_hi - r_lo, 0)
			}

			po.tolerated = tol
			if len(slab) > 0 {
				exact, eerr := tape.alloc_exact(len(slab), 8, c.allocator)
				if eerr != nil { po.err = eerr; return }
				copy(exact, slab[:])
				po.slab = exact[:len(slab)]
			}
		}

		tape.fan_each(opts.runner, rgs_read, scan_worker, &sctx)

		total_slab := u64(0)
		for &se in cols { total_slab += u64(len(se.name)) }
		for &po, slot in par_outs {
			if po.err != nil { return {}, po.err }
			tolerated ||= po.tolerated
			total_slab += u64(len(po.slab))
			total_surviving_rows += decoded_rgs[slot].kept_n
			if stats != nil {
				stats.rows_scanned += po.stats.rows_scanned
				stats.compressed_bytes_read += po.stats.compressed_bytes_read
				stats.uncompressed_bytes_decoded += po.stats.uncompressed_bytes_decoded
			}
		}
		if total_slab > u64(max(int)) || total_slab > mem_limit - total_cnodes_bytes {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
		if merr != nil { return {}, merr }
		off := u64(0)
		for &se, ci in cols {
			copy(merged[off:], se.name)
			key_nodes[ci] = {lo = off, n = u32(len(se.name)), kind = .String, role = .Key, spelling = elem_key_spelling(&se)}
			off += u64(len(se.name))
		}
		for &po, slot in par_outs {
			base := off
			if len(po.slab) > 0 {
				copy(merged[off:], po.slab)
				off += u64(len(po.slab))
			}
			for col in decoded_rgs[slot].cols {
				if col == nil { continue }
				#no_bounds_check for &n in col {
					if n.kind == .String || n.kind == .Bytes || n.kind == .Number {
						n.lo += base
					}
				}
			}
		}
		owned_src = merged[:int(total_slab)]
	} else {
		// Serial RowGroup decode.
		slab := make([dynamic]u8, allocator)
		defer delete(slab)
		for &se, ci in cols {
			lo := slab_append_checked(&slab, transmute([]u8)se.name, opts.budget, 0) or_return
			key_nodes[ci] = {lo = lo, n = u32(len(se.name)), kind = .String, role = .Key, spelling = elem_key_spelling(&se)}
		}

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
		steps := u64(0)

		for rgi, slot in sel_rg_indices {
			rg := &meta.row_groups[rgi]
			rg_rows := int(rg.num_rows)
			if stats != nil {
				stats.rows_scanned += rg.num_rows
			}
			col_slices, cserr := make([][]tape.Node, ncols, allocator)
			if cserr != nil { return {}, cserr }
			drg := &decoded_rgs[slot]
			drg^ = {rgi = rgi, start = rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

			for &lf, ci in tree.leaves {
				if !decode_cols[ci] { continue }
				if u64(rg_rows) > mem_limit / size_of(tape.Node) {
					return {}, tape.Exceeded{at = 0, kind = .Memory}
				}
				cnodes, cne := make([]tape.Node, rg_rows, allocator)
				if cne != nil { return {}, cne }
				drg.cols[ci] = cnodes
				decode_chunk_pages(
					src,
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
					opts.budget,
					&steps,
					&decomp_buf,
					&def_buf,
					&rep_buf,
					&idx_buf,
					stats,
					allocator,
					&zdec,
				) or_return
				if u64(len(slab)) > mem_limit - total_cnodes_bytes {
					return {}, tape.Exceeded{at = 0, kind = .Memory}
				}
			}

			r_lo := int(max(plan.row_lo - drg.start, 0))
			r_hi := int(min(plan.row_hi - drg.start, i64(rg_rows)))
			if filter != nil && filter.filter_rows && len(filter.preds) > 0 {
				rmask, rmerr := make([]bool, rg_rows, allocator)
				if rmerr != nil { return {}, rmerr }
				drg.row_mask = rmask
				kept := 0
				for r := r_lo; r < r_hi; r += 1 {
					match := true
					for pred, pi in filter.preds {
						pci := pred_cols[pi]
						if pci < 0 || drg.cols[pci] == nil {
							if pred.op != .Is_Null { match = false; break }
							continue
						}
						if !row_cell_matches_pred(slab[:], drg.cols[pci][r], pred) {
							match = false
							break
						}
					}
					if match {
						rmask[r] = true
						kept += 1
					}
				}
				drg.kept_n = kept
				total_surviving_rows += kept
			} else {
				drg.kept_n = max(r_hi - r_lo, 0)
				total_surviving_rows += drg.kept_n
			}
		}

		exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
		if serr != nil { return {}, serr }
		if len(slab) > 0 { copy(exact_src, slab[:]) }
		owned_src = exact_src[:len(slab)]
	}

	if stats != nil {
		stats.rows_returned = i64(total_surviving_rows)
	}

	// Case A: `demand == nil` -> full tabular document containing surviving filtered rows.
	if demand == nil {
		if u64(total_surviving_rows) > max(u64) / u64(1 + ncols) - 1 {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		total_nodes_u64 := 1 + u64(total_surviving_rows) * u64(1 + ncols)
		max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
		if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		if opts.budget.memory > 0 && u64(len(owned_src)) + total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		total_nodes := int(total_nodes_u64)
		nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
		defer if err != nil { free(raw_data(nodes), allocator) }

		counts, cerr := alloc_flat_counts(total_surviving_rows, ncols, allocator)
		if cerr != nil { return {}, cerr }
		defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

		nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = u16(min(total_surviving_rows, int(tape.MAX_CHILDREN)))}
		row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		w := 1
		#no_bounds_check for &drg in decoded_rgs {
			r_lo := int(max(plan.row_lo - drg.start, 0))
			r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
			for r := r_lo; r < r_hi; r += 1 {
				if drg.row_mask != nil && !drg.row_mask[r] { continue }
				nodes[w] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
				w += 1
				for ci in 0 ..< ncols {
					nodes[w] = drg.cols[ci][r]
					w += 1
				}
			}
		}
		ext, eerr := tape.make_tabular_ext(owned_src, key_nodes, opts.dups, total_surviving_rows, allocator)
		if eerr != nil { return {}, eerr }
		flags := tape.Doc_Flags{.Owns_Src}
		if tolerated { flags += {.Tolerated} }
		doc = {
			src        = owned_src,
			nodes      = nodes,
			format     = f,
			ext        = ext,
			flags      = flags,
			counts     = counts,
			root_close = u64(len(owned_src)),
			allocator  = allocator,
		}
		return doc, nil
	}

	// Case B: Fast direct partial document for depth-2 table projections (`All`/`Index`/`Slice` -> `Name`s).
	if use_fast_partial {
		if fast_doc, used, ferr := build_partial_fast(owned_src, f, cols, key_nodes, &meta, decoded_rgs[:], total_surviving_rows, demand, plan, has_filter, opts, tolerated, allocator); used {
			return fast_doc, ferr
		}
	}

	// Case C: General fallback over already-pruned decoded columns using `build.query`.
	_ = read
	kept_list := make([dynamic]int, allocator)
	defer delete(kept_list)
	for k, ci in keep_cols {
		if k { append(&kept_list, ci) or_return }
	}
	klen := len(kept_list)
	row_stride := u64(1 + 2 * klen)
	if u64(total_surviving_rows) > max(u64) / row_stride - 1 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	tmp_nodes_u64 := 1 + u64(total_surviving_rows) * row_stride
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if tmp_nodes_u64 > max_nodes || tmp_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && u64(len(owned_src)) + tmp_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	tmp_nodes_n := int(tmp_nodes_u64)
	tmp_raw, tnerr := tape.alloc_exact(tmp_nodes_n * size_of(tape.Node), align_of(tape.Node), allocator)
	if tnerr != nil { return {}, tnerr }
	tmp_nodes := ([^]tape.Node)(raw_data(tmp_raw))[:tmp_nodes_n]
	tmp_nodes[0] = {n = u32(tmp_nodes_n), kind = .Array, role = .Value, spelling = u16(min(total_surviving_rows, int(tape.MAX_CHILDREN)))}
	tmp_counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(tmp_counts_dyn)
	if total_surviving_rows >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&tmp_counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(total_surviving_rows)}); aerr != nil {
			free(raw_data(tmp_nodes), allocator)
			return {}, aerr
		}
	}
	w := 1
	rows_pruned := klen < ncols
	for &drg in decoded_rgs {
		r_lo := int(max(plan.row_lo - drg.start, 0))
		r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
		for r := r_lo; r < r_hi; r += 1 {
			if drg.row_mask != nil && !drg.row_mask[r] { continue }
			if klen >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(&tmp_counts_dyn, tape.Child_Count{node = tape.Node_Index(w), count = u32(klen)}); aerr != nil {
					free(raw_data(tmp_nodes), allocator)
					return {}, aerr
				}
			}
			tmp_nodes[w] = {n = u32(1 + 2 * klen), kind = .Object, role = .Value, spelling = u16(min(klen, int(tape.MAX_CHILDREN)))}
			w += 1
			for ci in kept_list {
				tmp_nodes[w] = key_nodes[ci]
				w += 1
				tmp_nodes[w] = drg.cols[ci][r]
				w += 1
			}
		}
	}
	tmp_counts: []tape.Child_Count
	if len(tmp_counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(tmp_counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			free(raw_data(tmp_nodes), allocator)
			return {}, cerr
		}
		tmp_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(tmp_counts_dyn)]
		copy(tmp_counts, tmp_counts_dyn[:])
	}
	tmp_doc := tape.Document{
		src        = owned_src,
		nodes      = tmp_nodes,
		format     = f,
		flags      = {.Owns_Src} + ({.Tolerated} if tolerated else {}),
		counts     = tmp_counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	owned_src = nil // ownership transferred to `tmp_doc`
	if derr := build.builder_dups(&tmp_doc, opts.dups, nil); derr != nil {
		return {}, derr
	}
	qdoc, qerr := build.query({doc = &tmp_doc}, demand, opts, allocator)
	if qerr != nil {
		tape.destroy(&tmp_doc)
		return {}, qerr
	}
	if rows_pruned {
		// Mark column-pruned row objects partial with the full schema column count so `tape.length`,
		// `tape.member` (`.Not_Loaded` on pruned columns), and writers uphold the partial-document contract.
		// Walk dynamically via `tape.node_after` because `builder_dups` may have compacted `tmp_doc.nodes`.
		pruned_sp := u16(min(ncols, int(tape.MAX_CHILDREN))) | tape.CONTAINER_PARTIAL
		row_count := 0
		for r_off := tape.Node_Index(1); int(r_off) < len(tmp_doc.nodes); r_off = tape.node_after(&tmp_doc, r_off) {
			tmp_doc.nodes[r_off].spelling = pruned_sp
			row_count += 1
		}
		if ncols >= int(tape.MAX_CHILDREN) {
			need_root := total_surviving_rows >= int(tape.MAX_CHILDREN)
			need_n := (1 if need_root else 0) + row_count
			craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
			if cerr != nil {
				tape.destroy(&qdoc)
				tape.destroy(&tmp_doc)
				return {}, cerr
			}
			new_counts := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
			ci := 0
			if need_root {
				new_counts[ci] = {node = tape.ROOT, count = u32(total_surviving_rows)}
				ci += 1
			}
			for r_off := tape.Node_Index(1); int(r_off) < len(tmp_doc.nodes); r_off = tape.node_after(&tmp_doc, r_off) {
				new_counts[ci] = {node = r_off, count = u32(ncols)}
				ci += 1
			}
			if raw_data(tmp_doc.counts) != nil {
				free(raw_data(tmp_doc.counts), allocator)
			}
			tmp_doc.counts = new_counts
		}
	}
	tmp_doc.partial = qdoc.partial
	qdoc.partial = nil
	tape.destroy(&qdoc)
	return tmp_doc, nil
}

@(private, require_results)
nested_rg_may_match :: proc(
	rg: ^Row_Group,
	tree: ^Schema_Tree,
	filter: ^Stat_Filter,
	dups: tape.Duplicates,
) -> bool {
	if filter == nil || len(filter.preds) == 0 {
		return true
	}
	if rg.num_rows == 0 {
		return false
	}
	root := &tree.nodes[tree.root]
	for pred in filter.preds {
		cidx := -1
		for child in root.children {
			if schema_node_name_equals(&tree.nodes[child], pred.column) {
				cidx = child
				if dups == .First { break }
			}
		}
		if cidx < 0 {
			if pred.op == .Is_Null { continue }
			return false
		}
		cn := &tree.nodes[cidx]
		if cn.kind != .Leaf {
			continue
		}
		li := cn.leaf_lo
		if li < 0 || li >= len(rg.columns) { continue }
		cc := &rg.columns[li]
		if !cc.has_meta || !cc.meta_data.has_statistics { continue }
		if !column_stats_may_match(tree.leaves[li].elem, &cc.meta_data.statistics, rg.num_rows, pred) {
			return false
		}
	}
	return true
}

@(private, require_results)
nested_row_matches_filter :: proc "contextless" (
	slab: []u8,
	row_nodes: []tape.Node,
	filter: ^Stat_Filter,
	dups: tape.Duplicates,
) -> bool {
	if filter == nil || !filter.filter_rows || len(filter.preds) == 0 {
		return true
	}
	if len(row_nodes) == 0 || row_nodes[0].kind != .Object {
		return false
	}
	for pred in filter.preds {
		matched_val := -1
		pos := 1
		end := int(row_nodes[0].n)
		for pos < end {
			kn := row_nodes[pos]
			vn := pos + 1
			if vn >= end { break }
			matched := false
			if kn.spelling & tape.SPELLING_LAX == 0 {
				matched = string(slab[kn.lo:][:kn.n]) == pred.column
			} else {
				ptok := tape.Token{lo = 0, n = u32(len(pred.column)), kind = .String}
				matched = same_text(slab, kn, transmute([]u8)pred.column, ptok)
			}
			if matched {
				matched_val = vn
				if dups == .First { break }
			}
			vlen := int(row_nodes[vn].n) if row_nodes[vn].kind >= .Array else 1
			pos = vn + max(vlen, 1)
		}
		if matched_val < 0 {
			if pred.op != .Is_Null { return false }
			continue
		}
		if !row_cell_matches_pred(slab, row_nodes[matched_val], pred) {
			return false
		}
	}
	return true
}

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
					if schema_node_name_equals(&tree.nodes[cidx], pred.column) {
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
							if schema_node_name_equals(&tree.nodes[cidx], s) {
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
			if has_filter && !nested_rg_may_match(&rg, tree, filter, dups) {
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
			steps := u64(0)
			rows_scanned := i64(0)
			rows_returned := 0

			for rgi in sel_rgs {
				rg := &meta.row_groups[rgi]
				rows_scanned += rg.num_rows
				streams := decode_nested_row_group_leaves(src, tree, rg, decode_leaves, &slab, lax_utf8, &tolerated, opts.budget, &steps, stats, allocator) or_return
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
			if opts.budget.memory > 0 && u64(len(slab)) + u64(len(nodes_dyn)) * size_of(tape.Node) > opts.budget.memory {
				return {}, tape.Exceeded{at = 0, kind = .Memory}
			}
			doc_built := false
			nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
			if nerr != nil { return {}, nerr }
			out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
			copy(out_nodes, nodes_dyn[:])
			defer if err != nil && !doc_built { free(raw_data(out_nodes), allocator) }

			out_counts: []tape.Child_Count
			if len(counts_dyn) > 0 {
				craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
				if cerr != nil { return {}, cerr }
				out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
				copy(out_counts, counts_dyn[:])
			}
			defer if err != nil && !doc_built && raw_data(out_counts) != nil { free(raw_data(out_counts), allocator) }

			exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
			if serr != nil { return {}, serr }
			if len(slab) > 0 { copy(exact_src, slab[:]) }
			owned_src := exact_src[:len(slab)]

			flags := tape.Doc_Flags{.Owns_Src}
			if tolerated { flags += {.Tolerated} }
			full_doc = {
				src        = owned_src,
				nodes      = out_nodes,
				format     = f,
				flags      = flags,
				counts     = out_counts,
				root_close = u64(len(owned_src)),
				allocator  = allocator,
			}
			doc_built = true
			if derr := build.builder_dups(&full_doc, opts.dups, nil); derr != nil {
				return {}, derr
			}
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
		if perr := attach_nested_pruned_partial(&full_doc, &qdoc, ncols, missing_names[:], tape.read_dups(f, opts.dups), allocator); perr != nil {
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

@(private = "file", require_results)
attach_nested_pruned_partial :: proc(
	full_doc: ^tape.Document,
	qdoc: ^tape.Document,
	ncols: int,
	missing_names: []string,
	dups: tape.Duplicates,
	allocator: runtime.Allocator,
) -> tape.Error {
	pruned_sp := u16(ncols) | tape.CONTAINER_PARTIAL
	row_count := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		full_doc.nodes[r_off].spelling = pruned_sp
		row_count += 1
	}
	if len(missing_names) == 0 || row_count == 0 {
		full_doc.partial = qdoc.partial
		qdoc.partial = nil
		return nil
	}

	old := qdoc.partial
	paths := max(len(old.starts) - 1, 0) if old != nil else 0
	old_answers := old.answers if old != nil else nil
	old_kept := old.kept if old != nil else nil
	old_missing := old.missing if old != nil else nil
	old_names := old.names if old != nil else nil
	use_dups := old.dups if old != nil else dups
	facts := old.facts if old != nil else true

	if u64(row_count) > u64(max(int)) / u64(len(missing_names)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	add_missing := row_count * len(missing_names)
	if add_missing > max(int) - len(old_missing) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	add_bytes := 0
	for m in missing_names {
		if len(m) > max(int) - add_bytes {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		add_bytes += len(m)
	}
	if add_bytes > max(int) - len(old_names) || u64(add_bytes) + u64(len(old_names)) > u64(max(u32)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}

	name_los, nlerr := make([]u32, len(missing_names), allocator)
	if nlerr != nil { return nlerr }
	defer delete(name_los, allocator)

	p, perr := tape.partial_block(
		paths,
		len(old_answers),
		len(old_kept),
		add_missing + len(old_missing),
		add_bytes + len(old_names),
		use_dups,
		allocator,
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
		name_los[i] = u32(nw)
		copy(p.names[nw:], m)
		nw += len(m)
	}
	if len(old_names) > 0 {
		copy(p.names[nw:], old_names)
	}

	oi := 0
	mw := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		for oi < len(old_missing) && old_missing[oi].node < r_off {
			om := old_missing[oi]
			p.missing[mw] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			mw += 1
			oi += 1
		}
		for m, i in missing_names {
			p.missing[mw] = {node = r_off, lo = name_los[i], n = u32(len(m))}
			mw += 1
		}
	}
	for oi < len(old_missing) {
		om := old_missing[oi]
		p.missing[mw] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
		mw += 1
		oi += 1
	}

	full_doc.partial = p
	return nil
}

@(private, require_results)
can_use_partial_fast :: proc "contextless" (
	demand: ^tape.Demand,
	ncols: int,
	dups: tape.Duplicates,
	has_filter: bool,
) -> bool {
	if demand == nil || demand.deep || demand.limited || demand.facts || dups == .All || ncols >= int(tape.MAX_CHILDREN) {
		return false
	}
	if len(demand.nodes) == 0 { return false }
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return false
	}
	re := demand.edges[root.edges]
	#partial switch s in re.step {
	case tape.All:
		if has_filter && s.limit > 0 { return false }
	case tape.Index, tape.Slice:
		if has_filter { return false }
	case:
		return false
	}
	rn := &demand.nodes[re.to]
	if rn.n_ends != 0 || rn.descend != 0 || rn.n_edges == 0 || rn.n_edges != rn.names {
		return false
	}
	for cei in rn.edges ..< rn.edges + rn.n_edges {
		if _, is_name := demand.edges[cei].step.(tape.Name); !is_name {
			return false
		}
		to := &demand.nodes[demand.edges[cei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return false
		}
		if .Keys in to.flags || .Whole not_in to.flags {
			return false
		}
	}
	return true
}

@(private, require_results)
build_partial_fast :: proc(
	owned_src: []u8,
	f: ^tape.Format,
	cols: []Schema_Element,
	key_nodes: []tape.Node,
	meta: ^File_Meta_Data,
	decoded_rgs: []$DRG,
	sel_rows: int,
	demand: ^tape.Demand,
	plan: Demand_Plan,
	has_filter: bool,
	opts: Options,
	tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, used: bool, err: tape.Error) {
	if len(cols) >= int(tape.MAX_CHILDREN) {
		return {}, false, nil
	}
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return {}, false, nil
	}
	re := demand.edges[root.edges]
	row_partial := false
	is_index_step := false
	#partial switch s in re.step {
	case tape.All:
		if has_filter {
			if s.limit > 0 { return {}, false, nil }
			row_partial = false
		} else {
			row_partial = s.limit > 0 && i64(s.limit) < meta.num_rows
		}
	case tape.Index:
		if has_filter { return {}, false, nil }
		row_partial = true
		is_index_step = true
	case tape.Slice:
		if has_filter { return {}, false, nil }
		row_partial = true
	case:
		return {}, false, nil
	}
	rn := &demand.nodes[re.to]
	if rn.n_ends != 0 || rn.descend != 0 || rn.n_edges == 0 || rn.n_edges != rn.names {
		return {}, false, nil
	}
	for cei in rn.edges ..< rn.edges + rn.n_edges {
		to := &demand.nodes[demand.edges[cei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return {}, false, nil
		}
		if .Keys in to.flags || .Whole not_in to.flags {
			return {}, false, nil
		}
	}

	Col_Pick :: struct {
		name:    string,
		col_idx: int,
		path_lo: u32,
		path_n:  u32,
	}
	picks, perr := make([]Col_Pick, int(rn.n_edges), allocator)
	if perr != nil { return {}, true, perr }
	defer delete(picks, allocator)

	dups := tape.read_dups(f, opts.dups)
	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	for i in 0 ..< int(rn.n_edges) {
		ce := demand.edges[rn.edges + u32(i)]
		cname_step, is_name := ce.step.(tape.Name)
		if !is_name { return {}, false, nil }
		cname := string(cname_step)
		to := &demand.nodes[ce.to]
		found_ci := -1
		for &se, ci in cols {
			if elem_name_equals(&se, cname) {
				found_ci = ci
				if dups == .First { break }
			}
		}
		picks[i] = {name = cname, col_idx = found_ci, path_lo = to.ends, path_n = to.n_ends}
		if found_ci >= 0 {
			kept_cols += 1
		} else {
			missing_cols += 1
			missing_name_bytes += len(cname)
		}
	}

	row_stride := u64(1 + 2 * kept_cols)
	if u64(sel_rows) > max(u64) / row_stride - 1 {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64 := 1 + u64(sel_rows) * row_stride
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && u64(len(owned_src)) + total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_nodes := int(total_nodes_u64)
	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, true, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	n_paths := len(demand.paths)
	oob_index := is_index_step && sel_rows == 0
	ans_per_row := 0
	for pk in picks {
		ans_per_row += int(pk.path_n)
	}
	if (ans_per_row > 0 && u64(sel_rows) > u64(max(int)) / u64(ans_per_row)) ||
	   (missing_cols > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_cols)) ||
	   (missing_name_bytes > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_name_bytes)) {
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_answers := ans_per_row if oob_index else sel_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := sel_rows * missing_name_bytes

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, dups, allocator)
	if part_err != nil { return {}, true, part_err }
	defer if err != nil { free(partial, allocator) }

	if !has_filter && (meta.num_rows < 0 || meta.num_rows > i64(max(int)) || meta.num_rows > i64(max(u32))) {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows_total := sel_rows if has_filter else int(meta.num_rows)
	counts: []tape.Child_Count
	if nrows_total >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, true, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
		counts[0] = {node = tape.ROOT, count = u32(nrows_total)}
	}
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	root_sp := u16(min(nrows_total, int(tape.MAX_CHILDREN)))
	if row_partial { root_sp |= tape.CONTAINER_PARTIAL }
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

	ncols_total := len(cols)
	in_schema_order := kept_cols == ncols_total
	if in_schema_order {
		seen_idx := 0
		for pk in picks {
			if pk.col_idx < 0 { continue }
			if pk.col_idx != seen_idx {
				in_schema_order = false
				break
			}
			seen_idx += 1
		}
	}
	row_partial_flag := tape.CONTAINER_PARTIAL if !in_schema_order else u16(0)
	row_sp := u16(min(ncols_total, int(tape.MAX_CHILDREN))) | row_partial_flag

	path_counts, pcerr := make([]u32, n_paths, allocator)
	if pcerr != nil { return {}, true, pcerr }
	defer delete(path_counts, allocator)
	ans_rows := u32(1) if oob_index else u32(sel_rows)
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += ans_rows
		}
	}
	acc := u32(0)
	for p in 0 ..< n_paths {
		partial.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial.starts[p]
	}
	partial.starts[n_paths] = acc

	if oob_index {
		for pk in picks {
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
		}
	}

	w := 1
	kept_w := 0
	miss_w := 0
	mname_w := 0
	#no_bounds_check for &drg in decoded_rgs {
		r_lo := int(max(plan.row_lo - drg.start, 0))
		r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
		for r := r_lo; r < r_hi; r += 1 {
			if drg.row_mask != nil && !drg.row_mask[r] { continue }
			row_node := tape.Node_Index(w)
			nodes[w] = {n = u32(1 + 2 * kept_cols), kind = .Object, role = .Value, spelling = row_sp}
			w += 1
			if row_partial {
				partial.kept[kept_w] = {node = row_node, index = u32(drg.start + i64(r))}
				kept_w += 1
			}
			for pk in picks {
				if pk.col_idx < 0 {
					copy(partial.names[mname_w:], pk.name)
					partial.missing[miss_w] = {node = row_node, lo = u32(mname_w), n = u32(len(pk.name))}
					mname_w += len(pk.name)
					miss_w += 1
					for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
						p := demand.ends[pi]
						partial.answers[path_counts[p]] = {node = row_node, outcome = .Missing}
						path_counts[p] += 1
					}
					continue
				}
				ci := pk.col_idx
				nodes[w] = key_nodes[ci]
				w += 1
				val_node := tape.Node_Index(w)
				nodes[w] = drg.cols[ci][r]
				w += 1
				for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
					p := demand.ends[pi]
					partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
					path_counts[p] += 1
				}
			}
		}
	}

	flags := tape.Doc_Flags{.Owns_Src}
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = owned_src,
		nodes      = nodes,
		format     = f,
		partial    = partial,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	return doc, true, nil
}
