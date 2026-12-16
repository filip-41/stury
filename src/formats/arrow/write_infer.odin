package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Document -> Apache Arrow `Schema` inference for flat (`Tabular_Ext`) and nested `tape.Document`s,
// backed by `ops_write.Columnar_Node` and `ops_write.columnar_infer_object_rows`.

@(private)
ARROW_INFER_CFG :: ops_write.Columnar_Infer_Config{
	elem_name              = "item",
	max_depth              = MAX_WRITE_DEPTH,
	list_depth_step        = 1,
	start_depth            = 0,
	depth_refusal          = .No_Spelling,
	nested_struct_nullable = true,
	check_time_utc         = false,
	allow_nested           = true,
}

@(private)
ARROW_FLAT_INFER_CFG :: ops_write.Columnar_Infer_Config{
	elem_name       = "item",
	max_depth       = MAX_WRITE_DEPTH,
	list_depth_step = 1,
	start_depth     = 0,
	depth_refusal   = .No_Spelling,
	check_time_utc  = false,
	allow_nested    = false,
	refuse_nested   = true,
}

@(private, require_results)
materialize_inferred_field :: proc(inf: ^ops_write.Columnar_Node, a: runtime.Allocator) -> (out: Field, err: runtime.Allocator_Error) {
	f: Field
	if len(inf.name) > 0 {
		cl, cerr := strings.clone(inf.name, a)
		if cerr != nil || len(cl) != len(inf.name) || raw_data(cl) == nil {
			delete(cl, a)
			return {}, cerr if cerr != nil else .Out_Of_Memory
		}
		f.name = cl
		f.name_owned = true
	}
	if !inf.seen {
		f.kind = .Null
	} else {
		switch inf.kind {
		case .Null:    f.kind = .Null
		case .Boolean: f.kind = .Bool
		case .Int64:   f.kind = .Int
		case .Double:  f.kind = .Floating_Point
		case .Utf8:    f.kind = .Utf8
		case .Binary:  f.kind = .Binary
		case .List:    f.kind = .List
		case .Struct:  f.kind = .Struct
		}
	}
	f.nullable = inf.nullable || f.kind == .Null
	switch inf.num {
	case .None:
	case .Int_Non_Neg, .Int_Signed:
		f.bit_width, f.is_signed = 64, true
	case .Uint:
		f.bit_width, f.is_signed = 64, false
	case .Float:
		f.precision = .Double
	}
	if f.kind == .Utf8 && inf.date_kind != .None {
		switch inf.date_kind {
		case .None:
		case .Local_Date:
			f.kind = .Date
			f.date_unit = .Day
		case .Local_Time:
			f.kind = .Time
			f.time_unit = .Microsecond
			f.bit_width = 64
		case .Local_Datetime:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
		case .Datetime:
			f.kind = .Timestamp
			f.time_unit = .Microsecond
			tz, terr := strings.clone("UTC", a)
			if terr != nil || len(tz) != 3 || raw_data(tz) == nil {
				delete(tz, a)
				return {}, terr if terr != nil else .Out_Of_Memory
			}
			f.timezone = tz
		}
	}
	defer if err != nil {
		if f.name_owned { delete(f.name, a) }
		if len(f.timezone) > 0 { delete(f.timezone, a) }
		destroy_fields(f.children, a)
	}
	if f.kind == .List && inf.elem != nil {
		ch := alloc_slice(Field, 1, a) or_return
		f.children = ch
		f.children[0] = materialize_inferred_field(inf.elem, a) or_return
	} else if f.kind == .Struct && len(inf.children) > 0 {
		ch := alloc_slice(Field, len(inf.children), a) or_return
		f.children = ch
		for c, i in inf.children {
			f.children[i] = materialize_inferred_field(c, a) or_return
		}
	}
	return f, nil
}

@(private, require_results)
infer_table_schema :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	uniform_nrows: int,
	sort_keys: bool,
	tab_tbl: ^tape.Table,
	tab_keys: []tape.Node,
	key_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (schema: Schema, err: Write_Error) {
	schema.allocator = a
	fast_text_num := tape.has_fast_text_numbers(doc)

	root := ops_write.Columnar_Node{kind = .Struct, seen = true}
	ch_dyn, cerr := make([dynamic]^ops_write.Columnar_Node, 0, len(tab_keys) if tab_tbl != nil else 16, a)
	if cerr != nil { return {}, cerr }
	root.children = ch_dyn
	root.child_map.allocator = a
	defer ops_write.columnar_root_destroy(&root, a)

	stack := make([dynamic]ops_write.Columnar_Infer_Frame, a)
	defer {
		for &fr in stack { tape.destroy_children(&fr.iter) }
		delete(stack)
	}
	visit_seq := u64(0)

	// Column-major fast path for uniform fixed-stride `Tabular_Ext` documents.
	if tab_tbl != nil && uniform_nrows > 0 {
		stride := tape.Node_Index(tab_tbl.width + 1)
		for htok, j in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, key_scratch)
			if st == .Out_Of_Memory {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				return {}, ops_write.Refused{0, .No_Spelling}
			}
			nf, aerr := ops_write.columnar_node_alloc(hname, false, a)
			if aerr != nil { return {}, aerr }
			if _, perr := append(&root.children, nf); perr != nil {
				ops_write.columnar_node_destroy(nf, a)
				return {}, perr
			}
			infer_uniform_tabular_col(doc, tab_tbl.first_row + 1 + tape.Node_Index(j), stride, uniform_nrows, fast_text_num, nf, &visit_seq, &stack, key_scratch, a) or_return
		}
	} else if tab_tbl != nil && len(rows) > 0 {
		ncols := len(tab_keys)
		for htok in tab_keys {
			hname, st := tape.decode_text_into(doc, htok, key_scratch)
			if st == .Out_Of_Memory {
				return {}, runtime.Allocator_Error.Out_Of_Memory
			}
			if st != .Ok {
				return {}, ops_write.Refused{0, .No_Spelling}
			}
			nf, aerr := ops_write.columnar_node_alloc(hname, false, a)
			if aerr != nil { return {}, aerr }
			if _, perr := append(&root.children, nf); perr != nil {
				ops_write.columnar_node_destroy(nf, a)
				return {}, perr
			}
		}

		nodes := raw_data(doc.nodes)
		src := doc.src
		cols_p := raw_data(root.children)
		r := tape.Reader{doc = doc}
		max_cells := 0
		for row_at in rows {
			rn := nodes[row_at]
			if rn.kind != .Object {
				return {}, ops_write.Refused{row_at, .Not_A_Table}
			}
			if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
				return {}, ops_write.Refused{row_at, .Partial}
			}
			cells := min(max(int(rn.n) - 1, 0), ncols)
			if cells > max_cells {
				max_cells = cells
			}
			for j in 0 ..< cells {
				cell_at := row_at + 1 + tape.Node_Index(j)
				t := nodes[cell_at]
				dst := cols_p[j]
				#partial switch t.kind {
				case .Null:
					dst.nullable = true
				case .True, .False:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Boolean, true
					} else if dst.kind != .Boolean {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					}
				case .Number:
					ops_write.columnar_merge_number(doc, src, cell_at, t, fast_text_num, dst) or_return
				case .String, .Plain:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Utf8, true
						if .Dates in doc.flags {
							dst.date_kind, _ = ops_write.columnar_node_date_kind(doc, cell_at, key_scratch)
						}
					} else if dst.kind != .Utf8 {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					} else if dst.date_kind != .None {
						dk, _ := ops_write.columnar_node_date_kind(doc, cell_at, key_scratch)
						if dk != dst.date_kind {
							dst.date_kind = .None
						}
					}
				case .Bytes:
					if !dst.seen || dst.kind == .Null {
						dst.kind, dst.seen = .Binary, true
					} else if dst.kind != .Binary {
						return {}, ops_write.Refused{cell_at, .No_Spelling}
					}
				case:
					ops_write.columnar_merge_value(doc, r, cell_at, dst, fast_text_num, ARROW_INFER_CFG, &visit_seq, &stack, key_scratch, a) or_return
				}
			}
			for j in cells ..< ncols {
				cols_p[j].nullable = true
			}
		}
		if max_cells < ncols {
			for j in max_cells ..< ncols {
				ops_write.columnar_node_destroy(root.children[j], a)
			}
			resize(&root.children, max_cells)
		}
	} else {
		row_vals := make([dynamic]tape.Node_Index, a)
		defer delete(row_vals)
		rows_seen := u64(0)
		_ = ops_write.columnar_infer_object_rows(
			doc, rows, &root, &row_vals, &rows_seen,
			ARROW_INFER_CFG, &visit_seq, &stack, key_scratch, a,
		) or_return
	}

	if sort_keys && len(root.children) > 0 {
		work := make([dynamic]^ops_write.Columnar_Node, 0, 16, a) or_return
		defer delete(work)
		ops_write.columnar_sort_tree(&root, &work) or_return
	}

	res := Schema{allocator = a}
	fields, ferr := alloc_slice(Field, len(root.children), a)
	if ferr != nil { return {}, ferr }
	res.fields = fields
	ok_ret := false
	defer if !ok_ret {
		destroy_schema(&res)
	}
	for c, i in root.children {
		mf, merr := materialize_inferred_field(c, a)
		if merr != nil { return {}, merr }
		if mf.kind == .List || mf.kind == .Struct {
			res.has_nested = true
		}
		res.fields[i] = mf
	}
	ok_ret = true
	return res, nil
}
