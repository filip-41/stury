package parquet

import "base:intrinsics"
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
	allow_nested    = false,
	refuse_nested   = false,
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

@(private = "file", require_results)
infer_merge_number :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	val: tape.Node_Index,
	t: tape.Node,
	fast_text_num: bool,
	col: ^Col_Infer,
) -> Write_Error {
	cur := col.num
	is_dsv := doc.format != nil && doc.format.options == .Dsv
	if intrinsics.expect(cur == .None && col.seen, false) {
		if is_dsv {
			col.phys, col.is_utf8, col.num, col.date_kind, col.time_utc, col.seen = .Byte_Array, true, .None, .None, false, true
			return nil
		}
		return ops_write.Refused{val, .No_Spelling}
	}
	next, ok := tape.widen_number_node(cur, doc, src, val, t, fast_text_num)
	if intrinsics.expect(!ok, false) {
		if is_dsv {
			col.phys, col.is_utf8, col.num, col.date_kind, col.time_utc, col.seen = .Byte_Array, true, .None, .None, false, true
			return nil
		}
		return ops_write.Refused{val, .No_Spelling}
	}
	if intrinsics.expect(next != cur, false) {
		col.num = next
		col.phys = .Double if next == .Float else .Int64
		col.seen = true
	}
	return nil
}

@(private = "file", require_results)
infer_cell :: #force_inline proc(
	doc: ^tape.Document,
	src: []u8,
	fast_text_num: bool,
	val: tape.Node_Index,
	t: tape.Node,
	col: ^Col_Infer,
	text_scratch: ^[dynamic]u8,
	has_nested: ^bool,
) -> Write_Error {
	is_dsv := doc.format != nil && doc.format.options == .Dsv
	#partial switch t.kind {
	case .Null:
		col.nullable = true
	case .True, .False:
		if !col.seen {
			col.phys, col.seen = .Boolean, true
		} else if col.phys != .Boolean {
			if is_dsv {
				col.phys, col.is_utf8, col.num, col.date_kind, col.time_utc = .Byte_Array, true, .None, .None, false
			} else {
				return ops_write.Refused{val, .No_Spelling}
			}
		}
	case .Number:
		return infer_merge_number(doc, src, val, t, fast_text_num, col)
	case .String, .Plain:
		if !col.seen {
			col.phys, col.is_utf8, col.seen = .Byte_Array, true, true
			if .Dates in doc.flags {
				dk, tu := ops_write.columnar_node_date_kind(doc, val, text_scratch)
				if dk != .None {
					col.date_kind = dk
					col.time_utc = tu
				}
			}
		} else if col.phys != .Byte_Array || !col.is_utf8 {
			if is_dsv {
				col.phys, col.is_utf8, col.num, col.date_kind, col.time_utc = .Byte_Array, true, .None, .None, false
			} else {
				return ops_write.Refused{val, .No_Spelling}
			}
		} else if col.date_kind != .None {
			if .Dates not_in doc.flags {
				col.date_kind = .None
				col.time_utc = false
			} else {
				dk, tu := ops_write.columnar_node_date_kind(doc, val, text_scratch)
				if dk != col.date_kind || (dk == .Local_Time && tu != col.time_utc) {
					col.date_kind = .None
					col.time_utc = false
				}
			}
		}
	case .Bytes:
		if !col.seen {
			col.phys, col.is_utf8, col.seen = .Byte_Array, false, true
		} else if col.phys != .Byte_Array || col.is_utf8 {
			return ops_write.Refused{val, .No_Spelling}
		}
	case .Array, .Object:
		has_nested^ = true
		return nil
	case:
		return ops_write.Refused{val, .Not_A_Table}
	}
	return nil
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
		col := Col_Infer{
			name      = n.name,
			num       = n.num,
			nullable  = n.nullable,
			seen      = n.seen,
			date_kind = n.date_kind,
			time_utc  = n.time_utc,
		}
		n.name = "" // ownership transferred to `cols[i]`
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
		cols[i] = col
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
		list := make([dynamic]Col_Infer, 0, len(tab_keys), a) or_return
		defer if err != nil || has_nested {
			for c in list { delete(c.name, a) }
			delete(list)
		}

		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, text_scratch)
			if st == .Out_Of_Memory { return nil, false, runtime.Allocator_Error.Out_Of_Memory }
			if st != .Ok { return nil, false, ops_write.Refused{0, .No_Spelling} }
			name_cp := strings.clone(hname, a) or_return
			if _, aerr := append(&list, Col_Infer{name = name_cp}); aerr != nil {
				delete(name_cp, a)
				return nil, false, aerr
			}
		}

		nodes := raw_data(doc.nodes)
		src := doc.src
		list_p := raw_data(list)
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
				infer_cell(doc, src, fast_text_num, val, nodes[val], &list_p[j], text_scratch, &has_nested) or_return
				if has_nested { return nil, true, nil }
			}
			for j in cells ..< ncols {
				list_p[j].nullable = true
			}
		}
		if max_cells < ncols {
			for j in max_cells ..< ncols {
				delete(list[j].name, a)
			}
			resize(&list, max_cells)
		}
		for &col in list {
			if !col.seen {
				col.phys = .Int32
				col.nullable = true
			}
		}
		shrink(&list)
		return list[:], false, nil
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
