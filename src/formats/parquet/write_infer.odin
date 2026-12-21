package parquet

import "base:runtime"
import "core:strings"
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
apply_date_kind_to_schema_element :: proc "contextless" (se: ^Schema_Element, dk: tape.Date_Kind, time_utc: bool) {
	switch dk {
	case .None:
	case .Local_Date:
		se.phys_type = .Int32
		se.converted = .Date
		se.logical = {kind = .Date}
	case .Local_Time:
		se.phys_type = .Int64
		se.converted = .Time_Micros if time_utc else .None
		se.logical = {kind = .Time, is_utc = time_utc, time_unit = .Micros}
	case .Datetime:
		se.phys_type = .Int64
		se.converted = .Timestamp_Micros
		se.logical = {kind = .Timestamp, is_utc = true, time_unit = .Micros}
	case .Local_Datetime:
		se.phys_type = .Int64
		se.converted = .None
		se.logical = {kind = .Timestamp, is_utc = false, time_unit = .Micros}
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
	if tab_tbl != nil && len(rows) > 0 {
		fast_text_num := tape.has_fast_text_numbers(doc)
		is_dsv := doc.format != nil && doc.format.options == .Dsv
		nodes_list := make([dynamic]ops_write.Columnar_Node, 0, len(tab_keys), a) or_return
		defer {
			for &n in nodes_list { delete(n.name, a) }
			delete(nodes_list)
		}

		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, text_scratch)
			if st == .Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
			if st != .Ok { return nil, false, ops_write.Refused{0, .No_Spelling} }
			name_cp := strings.clone(hname, a) or_return
			if _, aerr := append(&nodes_list, ops_write.Columnar_Node{name = name_cp}); aerr != nil {
				delete(name_cp, a)
				return nil, false, aerr
			}
		}

		nodes := raw_data(doc.nodes)
		src := doc.src
		list_p := raw_data(nodes_list)
		max_cells := 0
		#no_bounds_check for row_at in rows {
			rn := nodes[row_at]
			if rn.kind != .Object {
				return nil, false, ops_write.Refused{row_at, .Not_A_Table}
			}
			if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
				return nil, false, ops_write.Refused{row_at, .Partial}
			}
			cells := min(max(int(rn.n) - 1, 0), ncols)
			if cells > max_cells {
				max_cells = cells
			}
			for j in 0 ..< cells {
				val := row_at + 1 + tape.Node_Index(j)
				vt := nodes[val]
				handled, serr := ops_write.columnar_merge_scalar(doc, src, val, vt, &list_p[j], fast_text_num, true, is_dsv, text_scratch)
				if handled {
					if serr != nil { return nil, false, serr }
					continue
				}
				if vt.kind == .Array || vt.kind == .Object {
					return nil, true, nil
				}
				return nil, false, ops_write.Refused{val, .Not_A_Table}
			}
			for j in cells ..< ncols {
				list_p[j].nullable = true
			}
		}
		cols = make([]Col_Infer, max_cells, a) or_return
		for j in 0 ..< max_cells {
			cols[j] = node_to_col_infer(&nodes_list[j])
		}
		return cols, false, nil
	}

	root := ops_write.Columnar_Node{kind = .Struct, seen = true}
	root.children.allocator = a
	root.child_map.allocator = a
	defer ops_write.columnar_root_destroy(&root, a)
	row_vals := make([dynamic]tape.Node_Index, a)
	defer delete(row_vals)
	stack := make([dynamic]ops_write.Columnar_Infer_Frame, a)
	defer delete(stack)
	rows_seen, visit_seq: u64
	has_nested = ops_write.columnar_infer_object_rows(
		doc, rows, &root, &row_vals, &rows_seen,
		PARQUET_FLAT_INFER_CFG, &visit_seq, &stack, text_scratch, a,
	) or_return
	if has_nested { return nil, true, nil }
	cols = materialize_flat_cols(root.children[:], a) or_return
	return cols, false, nil
}
