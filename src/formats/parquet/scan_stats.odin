package parquet

import "base:intrinsics"
import "core:math"
import "stury:lib/core/tape"

// RowGroup min/max/null_count statistics pushdown and predicate resolution.

@(private, require_results)
column_stats_may_match :: proc "contextless" (se: ^Schema_Element, st: ^Statistics, num_rows: i64, pred: tape.Col_Pred, lax_utf8 := false, col_order := Column_Order.Unknown) -> bool {
	valid_nc := st.has_null_count && st.null_count >= 0 && st.null_count <= num_rows
	all_null := valid_nc && st.null_count == num_rows
	no_nulls := valid_nc && st.null_count == 0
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
	if needs_logical_int_format(se) || is_uuid_col(se) {
		return true
	}

	#partial switch se.phys_type {
	case .Int32:
		if len(st.min_value) < 4 || len(st.max_value) < 4 { return true }
		if is_unsigned_column(se) {
			if st.is_legacy || col_order != .Type_Defined { return true }
			mn := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(st.min_value)))))
			mx := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(st.max_value)))))
			return eval_range_int(u64, mn, mx, no_nulls, pred.op, pred.value)
		}
		mn := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(st.min_value)))))
		mx := i64(i32(intrinsics.unaligned_load((^i32le)(raw_data(st.max_value)))))
		return eval_range_int(i64, mn, mx, no_nulls, pred.op, pred.value)
	case .Int64:
		if len(st.min_value) < 8 || len(st.max_value) < 8 { return true }
		if is_unsigned_column(se) {
			if st.is_legacy || col_order != .Type_Defined { return true }
			mn := u64(intrinsics.unaligned_load((^u64le)(raw_data(st.min_value))))
			mx := u64(intrinsics.unaligned_load((^u64le)(raw_data(st.max_value))))
			return eval_range_int(u64, mn, mx, no_nulls, pred.op, pred.value)
		}
		mn := i64(intrinsics.unaligned_load((^i64le)(raw_data(st.min_value))))
		mx := i64(intrinsics.unaligned_load((^i64le)(raw_data(st.max_value))))
		return eval_range_int(i64, mn, mx, no_nulls, pred.op, pred.value)
	case .Float:
		if st.is_legacy || col_order != .Type_Defined { return true }
		if len(st.min_value) < 4 || len(st.max_value) < 4 { return true }
		mn := f64(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(st.min_value)))))
		mx := f64(transmute(f32)u32(intrinsics.unaligned_load((^u32le)(raw_data(st.max_value)))))
		return eval_range_f64(mn, mx, pred.op, pred.value)
	case .Double:
		if st.is_legacy || col_order != .Type_Defined { return true }
		if len(st.min_value) < 8 || len(st.max_value) < 8 { return true }
		mn := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(st.min_value))))
		mx := transmute(f64)u64(intrinsics.unaligned_load((^u64le)(raw_data(st.max_value))))
		return eval_range_f64(mn, mx, pred.op, pred.value)
	case .Boolean:
		if len(st.min_value) < 1 || len(st.max_value) < 1 { return true }
		mn := i64(1 if st.min_value[0] != 0 else 0)
		mx := i64(1 if st.max_value[0] != 0 else 0)
		if bv, ok := pred.value.(bool); ok {
			return eval_range_int(i64, mn, mx, no_nulls, pred.op, i64(1 if bv else 0))
		}
		return true
	case .Byte_Array:
		if st.is_legacy || col_order != .Type_Defined || (lax_utf8 && schema_element_is_utf8(se)) { return true }
		sv, ok := pred.value.(string)
		if !ok { return true }
		return eval_range_ord(string(st.min_value), string(st.max_value), sv, no_nulls, pred.op)
	}
	return true
}

@(private = "file", require_results)
eval_range_ord :: #force_inline proc "contextless" (mn, mx, v: $T, no_nulls: bool, op: tape.Col_Op) -> bool {
	if mn > mx { return true }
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
eval_range_int :: proc "contextless" ($T: typeid, mn, mx: T, no_nulls: bool, op: tape.Col_Op, val: tape.Col_Value) -> bool {
	Other :: u64 when T == i64 else i64
	v: T
	#partial switch x in val {
	case T: v = x
	case Other:
		when T == u64 {
			if x < 0 {
				#partial switch op {
				case .Eq, .Lt, .Le: return false
				case .Ne, .Gt, .Ge: return true
				}
			}
			v = u64(x)
		} else {
			if x > u64(max(i64)) {
				#partial switch op {
				case .Eq, .Gt, .Ge: return false
				case .Ne, .Lt, .Le: return true
				}
			}
			v = i64(x)
		}
	case f64:
		when T == i64 {
			if math.is_nan(x) || math.abs(x) >= 9_007_199_254_740_992.0 || mn <= -(i64(1) << 53) || mx >= (i64(1) << 53) {
				return true
			}
		} else {
			if math.is_nan(x) || math.abs(x) >= 9_007_199_254_740_992.0 || mx >= (u64(1) << 53) {
				return true
			}
		}
		return eval_range_f64(f64(mn), f64(mx), op, val, allow_nan = false, no_nulls = no_nulls)
	case:
		return true
	}
	return eval_range_ord(mn, mx, v, no_nulls, op)
}

@(private = "file", require_results)
eval_range_f64 :: proc "contextless" (mn, mx: f64, op: tape.Col_Op, val: tape.Col_Value, allow_nan := true, no_nulls := false) -> bool {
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
	if op == .Ne && allow_nan {
		return true // Parquet float/double min/max ignore NaN rows, which satisfy `NaN != v`.
	}
	return eval_range_ord(mn, mx, v, no_nulls && !allow_nan, op)
}

@(private)
Resolved_Pred :: struct {
	col_idx:  int, // index in `tree.nodes[tree.root].children`
	leaf_idx: int, // index in `tree.leaves`
	pred:     tape.Col_Pred,
}

// True iff `pred` can be evaluated soundly against `se` without type-mismatch or logical-formatting divergence.
@(private = "file", require_results)
pred_matches_schema_elem :: proc "contextless" (se: ^Schema_Element, pred: tape.Col_Pred) -> bool {
	if pred.op == .Is_Null || pred.op == .Is_Not_Null {
		return true
	}
	if needs_logical_int_format(se) || is_uuid_col(se) {
		return false
	}
	kind: tape.Col_Scalar_Kind
	#partial switch se.phys_type {
	case .Int32:          kind = .Int32
	case .Int64:          kind = .Int64
	case .Float, .Double: kind = .Float
	case .Boolean:        kind = .Bool
	case .Byte_Array:     if schema_element_is_utf8(se) { kind = .Utf8 }
	}
	return tape.col_pred_matches_kind(kind, pred)
}

// Resolves sound pushdown predicates from `filter` against `tree`. Sets `always_false` when a missing
// column guarantees zero matching rows; ignores non-leaf, repeated, duplicate, or type-mismatched predicates.
@(private, require_results)
resolve_stat_preds :: #force_no_inline proc "contextless" (
	tree: ^Schema_Tree,
	filter: ^tape.Col_Filter,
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
resolved_rg_may_match :: proc "contextless" (rg: ^Row_Group, tree: ^Schema_Tree, preds: []Resolved_Pred, lax_utf8 := false, column_orders: []Column_Order = nil) -> bool {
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
		co := column_orders[rp.leaf_idx] if rp.leaf_idx < len(column_orders) else Column_Order.Unknown
		if !column_stats_may_match(tree.leaves[rp.leaf_idx].elem, &cc.meta_data.statistics, rg.num_rows, rp.pred, lax_utf8, co) {
			return false
		}
	}
	return true
}
