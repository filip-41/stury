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

// Returns false iff `rg`'s column statistics prove no row in `rg` can satisfy `filter`.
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
		if st.is_legacy { return true }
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
	case i64: v = f64(x)
	case u64: v = f64(x)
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

@(private = "file", require_results)
cmp_ord :: #force_inline proc "contextless" (a, b: $T, op: Stat_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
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
			case i64: return cmp_ord(ai, pv, pred.op)
			case u64:
				if ai < 0 { return pred.op == .Ne || pred.op == .Lt || pred.op == .Le }
				return cmp_ord(u64(ai), pv, pred.op)
			case f64: return cmp_ord(f64(ai), pv, pred.op)
			}
		case .Uint:
			au := num.bits
			#partial switch pv in pred.value {
			case u64: return cmp_ord(au, pv, pred.op)
			case i64:
				if pv < 0 { return pred.op == .Ne || pred.op == .Gt || pred.op == .Ge }
				return cmp_ord(au, u64(pv), pred.op)
			case f64: return cmp_ord(f64(au), pv, pred.op)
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
			return cmp_ord(af, pf, pred.op)
		case .Wide:
			return false
		}
	case .String, .Bytes:
		sv, ok := pred.value.(string)
		if !ok { return false }
		if cell.spelling & tape.SPELLING_LAX != 0 && (pred.op == .Eq || pred.op == .Ne) {
			ptok := tape.Token{lo = 0, n = u32(len(sv)), kind = .String}
			eq := same_text(slab, cell, transmute([]u8)sv, ptok)
			return eq if pred.op == .Eq else !eq
		}
		return cmp_ord(string(slab[cell.lo:][:cell.n]), sv, pred.op)
	}
	return false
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
		case i64, u64: return true
		case f64:      return !math.is_nan(v)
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
resolved_rg_may_match :: proc "contextless" (rg: ^Row_Group, tree: ^Schema_Tree, preds: []Resolved_Pred) -> bool {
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
		if !column_stats_may_match(tree.leaves[rp.leaf_idx].elem, &cc.meta_data.statistics, rg.num_rows, rp.pred) {
			return false
		}
	}
	return true
}
