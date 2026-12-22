package parquet

import "base:runtime"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Schema inference from a flat `tape.Document` (tabular fast path + shared `ops_write.columnar_infer_object_rows`).

@(private)
Col_Infer :: struct {
	name:      string,
	phys:      Physical_Type,
	num:       tape.Number_Domain,
	is_utf8:   bool,
	nullable:  bool,
	seen:      bool,
	date_kind: tape.Date_Kind,
	time_utc:  bool,
	has_nanos: bool,
}

@(private)
PARQUET_FLAT_INFER_CFG :: ops_write.Columnar_Infer_Config{
	elem_name       = "element",
	max_depth       = u64(tape.DEFAULT_DEPTH),
	list_depth_step = 2,
	start_depth     = 1,
	depth_refusal   = .Malformed,
	check_time_utc  = true,
	nested          = .Stop,
}

@(private)
apply_date_kind_to_schema_element :: proc "contextless" (se: ^Schema_Element, dk: tape.Date_Kind, time_utc: bool, has_nanos := false) {
	unit := Time_Unit.Nanos if has_nanos else .Micros
	switch dk {
	case .None:
	case .Local_Date:
		se.phys_type = .Int32
		se.converted = .Date
		se.logical = {kind = .Date}
	case .Local_Time:
		se.phys_type = .Int64
		se.converted = .None if has_nanos else (.Time_Micros if time_utc else .None)
		se.logical = {kind = .Time, is_utc = time_utc, time_unit = unit}
	case .Datetime:
		se.phys_type = .Int64
		se.converted = .None if has_nanos else .Timestamp_Micros
		se.logical = {kind = .Timestamp, is_utc = true, time_unit = unit}
	case .Local_Datetime:
		se.phys_type = .Int64
		se.converted = .None
		se.logical = {kind = .Timestamp, is_utc = false, time_unit = unit}
	}
}

@(private = "file")
node_to_col_infer :: proc "contextless" (n: ^ops_write.Columnar_Node) -> Col_Infer {
	col := Col_Infer{
		name      = n.name,
		num       = n.num,
		nullable  = n.nullable,
		seen      = n.seen,
		date_kind = n.date_kind,
		time_utc  = n.time_utc,
		has_nanos = n.has_nanos,
	}
	n.name = "" // ownership transferred to `col`
	if !n.seen || n.kind == .Null {
		col.phys = .Int32
		col.nullable = true
	} else {
		#partial switch n.kind {
		case .Boolean: col.phys = .Boolean
		case .Int64:   col.phys = .Int64
		case .Double:  col.phys = .Double
		case .Utf8:    col.phys, col.is_utf8 = .Byte_Array, true
		case .Binary:  col.phys, col.is_utf8 = .Byte_Array, false
		}
	}
	return col
}

// Materializes flat `ops_write.Columnar_Node` columns into `[]Col_Infer`, transferring `name` ownership.
// Columns that saw only nulls default to optional `INT32` (Parquet has no physical null type).
@(private, require_results)
materialize_flat_cols :: proc(nodes: []^ops_write.Columnar_Node, a: runtime.Allocator) -> (cols: []Col_Infer, err: runtime.Allocator_Error) {
	if len(nodes) == 0 {
		return nil, nil
	}
	cols = make([]Col_Infer, len(nodes), a) or_return
	for n, i in nodes {
		cols[i] = node_to_col_infer(n)
	}
	return cols, nil
}

@(private, require_results)
infer_parquet_columns :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	tab_tbl: ^tape.Table,
	tab_keys: []tape.Node,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (cols: []Col_Infer, has_nested: bool, err: Write_Error) {
	root := ops_write.Columnar_Node{kind = .Struct, seen = true}
	root.children.allocator = a
	root.child_map.allocator = a
	defer ops_write.columnar_root_destroy(&root, a)
	stack := make([dynamic]ops_write.Columnar_Infer_Frame, a)
	defer delete(stack)
	rows_seen, visit_seq: u64

	if tab_tbl != nil && len(rows) > 0 {
		fast_text_num := tape.has_fast_text_numbers(doc)
		stride := tape.Node_Index(tab_tbl.width + 1)
		uniform := tab_tbl.width > 0
		if uniform {
			nodes := raw_data(doc.nodes)
			expected := u64(tab_tbl.first_row)
			#no_bounds_check for row_at in rows {
				rn := nodes[row_at]
				if u64(row_at) != expected || rn.kind != .Object || rn.n != u32(stride) || rn.spelling & tape.CONTAINER_PARTIAL != 0 {
					uniform = false
					break
				}
				expected += u64(stride)
			}
		}
		if uniform {
			fell_back := ops_write.columnar_decode_tab_cols(doc, tab_keys, &root, text_scratch, a) or_return
			if !fell_back {
				for nf, j in root.children {
					fk := ops_write.columnar_infer_uniform_tabular_col(doc, tab_tbl.first_row + 1 + tape.Node_Index(j), stride, len(rows), fast_text_num, nf, text_scratch, true, false) or_return
					if fk >= 0 {
						return nil, true, nil
					}
				}
				cols = materialize_flat_cols(root.children[:], a) or_return
				return cols, false, nil
			}
		} else {
			tab_nested, fell_back := ops_write.columnar_infer_tabular_rows(
				doc, rows, tab_keys, &root, fast_text_num,
				PARQUET_FLAT_INFER_CFG, &visit_seq, &stack, text_scratch, a,
			) or_return
			if tab_nested { return nil, true, nil }
			if !fell_back {
				cols = materialize_flat_cols(root.children[:], a) or_return
				return cols, false, nil
			}
		}
	}

	row_vals := make([dynamic]tape.Node_Index, a)
	defer delete(row_vals)
	has_nested = ops_write.columnar_infer_object_rows(
		doc, rows, &root, &row_vals, &rows_seen,
		PARQUET_FLAT_INFER_CFG, &visit_seq, &stack, text_scratch, a,
	) or_return
	if has_nested { return nil, true, nil }
	cols = materialize_flat_cols(root.children[:], a) or_return
	return cols, false, nil
}
