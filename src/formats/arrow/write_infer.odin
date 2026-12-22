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
	depth_refusal          = .No_Spelling,
	nested_struct_nullable = false,
	preserve_decimal       = true,
	nested                 = .Allow,
}

@(private)
ARROW_FLAT_INFER_CFG :: ops_write.Columnar_Infer_Config{
	elem_name        = "item",
	max_depth        = MAX_WRITE_DEPTH,
	list_depth_step  = 1,
	depth_refusal    = .No_Spelling,
	preserve_decimal = true,
	nested           = .Refuse,
}

@(private, require_results)
materialize_inferred_field :: proc(inf: ^ops_write.Columnar_Node, a: runtime.Allocator) -> (out: Field, err: runtime.Allocator_Error) {
	f: Field
	defer if err != nil {
		if f.name_owned { delete(f.name, a) }
		destroy_fields(f.children, a)
	}
	if len(inf.name) > 0 {
		f.name = strings.clone(inf.name, a) or_return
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
	if inf.dec_seen {
		total_prec := max(int(inf.dec_int_digits) + int(inf.dec_scale), 1)
		if total_prec <= 76 {
			f.kind = .Decimal
			f.dec_prec = i32(total_prec)
			f.dec_scale = i32(inf.dec_scale)
			f.bit_width = 128 if total_prec <= 38 else 256
		}
	}
	if f.kind == .Utf8 && inf.date_kind != .None {
		#partial switch inf.date_kind {
		case .Local_Date:
			f.kind = .Date
			f.date_unit = .Day
		case .Local_Time:
			f.kind = .Time
			f.time_unit = .Nanosecond if inf.has_nanos else .Microsecond
			f.bit_width = 64
		case .Local_Datetime:
			f.kind = .Timestamp
			f.time_unit = .Nanosecond if inf.has_nanos else .Microsecond
		case .Datetime:
			f.kind = .Timestamp
			f.time_unit = .Nanosecond if inf.has_nanos else .Microsecond
			f.timezone = "UTC"
		}
	}
	if f.kind == .List && inf.elem != nil {
		f.children = tape.alloc_slice(Field, 1, a) or_return
		f.children[0] = materialize_inferred_field(inf.elem, a) or_return
	} else if f.kind == .Struct && len(inf.children) > 0 {
		f.children = tape.alloc_slice(Field, len(inf.children), a) or_return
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
	fast_text_num := tape.has_fast_text_numbers(doc)

	root := ops_write.Columnar_Node{kind = .Struct, seen = true}
	ch_dyn, cerr := make([dynamic]^ops_write.Columnar_Node, 0, len(tab_keys) if tab_tbl != nil else 16, a)
	if cerr != nil { return {}, cerr }
	root.children = ch_dyn
	root.child_map.allocator = a
	defer ops_write.columnar_root_destroy(&root, a)

	stack := make([dynamic]ops_write.Columnar_Infer_Frame, a)
	defer delete(stack)
	visit_seq := u64(0)

	// Fast paths for `Tabular_Ext` documents (uniform fixed-stride column-major, or ragged row-wise).
	use_obj_rows := tab_tbl == nil
	if tab_tbl != nil && uniform_nrows > 0 {
		fell_back := ops_write.columnar_decode_tab_cols(doc, tab_keys, &root, key_scratch, a) or_return
		if fell_back {
			use_obj_rows = true
		} else {
			stride := tape.Node_Index(tab_tbl.width + 1)
			r := tape.Reader{doc = doc}
			for nf, j in root.children {
				first_cell := tab_tbl.first_row + 1 + tape.Node_Index(j)
				fk := ops_write.columnar_infer_uniform_tabular_col(doc, first_cell, stride, uniform_nrows, fast_text_num, nf, key_scratch, false, true) or_return
				if fk >= 0 {
					at := first_cell + tape.Node_Index(fk) * stride
					for k := fk; k < uniform_nrows; k += 1 {
						ops_write.columnar_merge_value(doc, r, at, nf, fast_text_num, ARROW_INFER_CFG, &visit_seq, &stack, key_scratch, a) or_return
						at += stride
					}
				}
			}
		}
	} else if tab_tbl != nil {
		_, fell_back := ops_write.columnar_infer_tabular_rows(
			doc, rows, tab_keys, &root, fast_text_num,
			ARROW_INFER_CFG, &visit_seq, &stack, key_scratch, a,
		) or_return
		if fell_back {
			use_obj_rows = true
		}
	}
	if use_obj_rows {
		row_vals := make([dynamic]tape.Node_Index, a)
		defer delete(row_vals)
		rows_seen := u64(0)
		_ = ops_write.columnar_infer_object_rows(
			doc, rows, &root, &row_vals, &rows_seen,
			ARROW_INFER_CFG, &visit_seq, &stack, key_scratch, a,
		) or_return
	}

	if len(root.children) > 0 && (sort_keys || uniform_nrows == 0) {
		work := make([dynamic]^ops_write.Columnar_Node, 0, 16, a) or_return
		defer delete(work)
		if uniform_nrows == 0 {
			ops_write.columnar_finalize_nullability(&root, &work) or_return
		}
		if sort_keys {
			ops_write.columnar_sort_tree(&root, &work) or_return
		}
	}

	res := Schema{allocator = a}
	fields, ferr := tape.alloc_slice(Field, len(root.children), a)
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
