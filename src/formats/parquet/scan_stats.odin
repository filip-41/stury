package parquet

import "base:intrinsics"
import "core:math"
import "stury:lib/core/tape"

// RowGroup min/max/null_count statistics pushdown and per-row predicate evaluation.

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

// Predicate pushdown types evaluated against Parquet `RowGroup` `ColumnMetaData.statistics` and decoded cells.
Stat_Op :: tape.Col_Op
Stat_Value :: tape.Col_Value
Stat_Pred :: tape.Col_Pred
Stat_Filter :: tape.Col_Filter

// Returns false iff `rg`'s column statistics prove no row in `rg` can satisfy `filter`.
@(require_results)
row_group_may_match :: proc "contextless" (rg: ^Row_Group, cols: []Schema_Element, filter: ^Stat_Filter, dups := tape.Duplicates.First, lax_utf8 := false) -> bool {
	if filter == nil || len(filter.preds) == 0 {
		return true
	}
	if rg.num_rows == 0 {
		return false
	}
	for pred in filter.preds {
		ci := -1
		for &se, i in cols {
			if name_equals(se.name, se.name_invalid_utf8, pred.column) {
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
		if !column_stats_may_match(&cols[ci], &cc.meta_data.statistics, rg.num_rows, pred, lax_utf8) {
			return false
		}
	}
	return true
}

@(private, require_results)
column_stats_may_match :: proc "contextless" (se: ^Schema_Element, st: ^Statistics, num_rows: i64, pred: Stat_Pred, lax_utf8 := false) -> bool {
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
	// Formatted logical types (Date/Time/Timestamp/Decimal/UUID) are formatted into text;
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
		if st.is_legacy || (lax_utf8 && schema_element_is_utf8(se)) { return true }
		sv, ok := pred.value.(string)
		if !ok { return true }
		return eval_range_ord(string(st.min_value), string(st.max_value), sv, no_nulls, pred.op)
	}
	return true
}

@(private = "file", require_results)
eval_range_ord :: #force_inline proc "contextless" (mn, mx, v: $T, no_nulls: bool, op: Stat_Op) -> bool {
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

@(private = "file", require_results)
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
		if math.is_nan(x) || math.abs(x) >= 9_007_199_254_740_992.0 || mn <= -(i64(1) << 53) || mx >= (i64(1) << 53) {
			return true
		}
		return eval_range_f64(f64(mn), f64(mx), no_nulls, op, val)
	case:
		return true
	}
	return eval_range_ord(mn, mx, v, no_nulls, op)
}

@(private = "file", require_results)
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
		if math.is_nan(x) || math.abs(x) >= 9_007_199_254_740_992.0 || mx >= (u64(1) << 53) {
			return true
		}
		return eval_range_f64(f64(mn), f64(mx), no_nulls, op, val)
	case:
		return true
	}
	return eval_range_ord(mn, mx, v, no_nulls, op)
}

@(private = "file", require_results)
eval_range_f64 :: proc "contextless" (mn, mx: f64, no_nulls: bool, op: Stat_Op, val: Stat_Value) -> bool {
	_ = no_nulls
	if math.is_nan(mn) || math.is_nan(mx) {
		return true
	}
	v: f64
	#partial switch x in val {
	case f64: v = x
	case i64:
		if x <= -(i64(1) << 53) || x >= (i64(1) << 53) {
			return true
		}
		v = f64(x)
	case u64:
		if x >= (u64(1) << 53) {
			return true
		}
		v = f64(x)
	case:     return true
	}
	if math.is_nan(v) {
		return true
	}
	if op == .Ne {
		return true // Parquet float/double min/max ignore NaN rows, which satisfy `NaN != v`.
	}
	return eval_range_ord(mn, mx, v, false, op)
}

@(private, require_results)
nested_rg_may_match :: proc(
	rg: ^Row_Group,
	tree: ^Schema_Tree,
	filter: ^Stat_Filter,
	dups: tape.Duplicates,
	lax_utf8 := false,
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
			sn := &tree.nodes[child]
			if name_equals(sn.name, sn.name_invalid_utf8, pred.column) {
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
		if !column_stats_may_match(tree.leaves[li].elem, &cc.meta_data.statistics, rg.num_rows, pred, lax_utf8) {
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
		if !tape.col_cell_matches_pred(slab, row_nodes[matched_val], pred, number_value) {
			return false
		}
	}
	return true
}

@(private)
MAX_PUSHED_PREDS :: 16

@(private)
Resolved_Pred :: struct {
	col_idx:  int, // index in `tree.nodes[tree.root].children`
	leaf_idx: int, // index in `tree.leaves`
	pred:     Stat_Pred,
}

// True iff `pred` can be evaluated soundly against `se` without type-mismatch or logical-formatting divergence.
@(private, require_results)
pred_matches_schema_elem :: proc "contextless" (se: ^Schema_Element, pred: Stat_Pred) -> bool {
	if needs_logical_int_format(se) || is_decimal_col(se) || is_uuid_col(se) {
		return false
	}
	if pred.op == .Is_Null || pred.op == .Is_Not_Null {
		return true
	}
	#partial switch se.phys_type {
	case .Int32:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:      return !math.is_nan(v)
		}
	case .Int64:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:      return !math.is_nan(v) && math.abs(v) < 9_007_199_254_740_992.0
		}
	case .Float, .Double:
		#partial switch v in pred.value {
		case i64: return v > -(i64(1) << 53) && v < (i64(1) << 53)
		case u64: return v < (u64(1) << 53)
		case f64: return !math.is_nan(v)
		}
	case .Boolean:
		_, ok := pred.value.(bool)
		return ok
	case .Byte_Array:
		if !schema_element_is_utf8(se) { return false }
		_, ok := pred.value.(string)
		return ok
	}
	return false
}

// Resolves sound pushdown predicates from `filter` against `tree`. Sets `always_false` when a missing
// column guarantees zero matching rows; ignores non-leaf, repeated, duplicate, or type-mismatched predicates.
@(private, require_results)
resolve_stat_preds :: #force_no_inline proc "contextless" (
	tree: ^Schema_Tree,
	filter: ^Stat_Filter,
	has_dup_cols: bool,
	out: []Resolved_Pred,
) -> (n: int, always_false: bool) {
	if filter == nil || len(filter.preds) == 0 || has_dup_cols {
		return 0, false
	}
	root := &tree.nodes[tree.root]
	for pred in filter.preds {
		found_ci := -1
		for cidx, ci in root.children {
			sn := &tree.nodes[cidx]
			if name_equals(sn.name, sn.name_invalid_utf8, pred.column) {
				found_ci = ci
				break
			}
		}
		if found_ci < 0 {
			if pred.op != .Is_Null {
				return 0, true
			}
			continue
		}
		cn := &tree.nodes[root.children[found_ci]]
		if cn.kind != .Leaf {
			continue
		}
		li := cn.leaf_lo
		if li < 0 || li >= len(tree.leaves) || tree.leaves[li].max_rep != 0 {
			continue
		}
		if !pred_matches_schema_elem(tree.leaves[li].elem, pred) {
			continue
		}
		if n < len(out) {
			out[n] = {col_idx = found_ci, leaf_idx = li, pred = pred}
			n += 1
		}
	}
	return n, false
}

// Returns false iff `rg`'s column statistics prove no row in `rg` can satisfy `preds`.
@(private, require_results)
resolved_rg_may_match :: proc "contextless" (rg: ^Row_Group, tree: ^Schema_Tree, preds: []Resolved_Pred, lax_utf8 := false) -> bool {
	if len(preds) == 0 {
		return true
	}
	if rg.num_rows == 0 {
		return false
	}
	for rp in preds {
		if rp.leaf_idx < 0 || rp.leaf_idx >= len(rg.columns) {
			continue
		}
		cc := &rg.columns[rp.leaf_idx]
		if !cc.has_meta || !cc.meta_data.has_statistics {
			continue
		}
		if !column_stats_may_match(tree.leaves[rp.leaf_idx].elem, &cc.meta_data.statistics, rg.num_rows, rp.pred, lax_utf8) {
			return false
		}
	}
	return true
}
