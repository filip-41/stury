package parquet

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Schema inference from a flat `tape.Document` (tabular fast path + general object-row fallback).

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

@(private, require_results)
infer_node_date_kind :: proc(
	doc: ^tape.Document,
	val: tape.Node_Index,
	text_scratch: ^[dynamic]u8,
) -> (dk: tape.Date_Kind, time_utc: bool, ok: bool) {
	if .Dates not_in doc.flags {
		return .None, false, false
	}
	dk = tape.date_kind(doc, val)
	if dk == .None {
		return .None, false, false
	}
	t := doc.nodes[val]
	s: string
	if .Held not_in doc.flags && t.spelling & tape.SPELLING_DECODE == 0 {
		s = string(doc.src[t.lo:][:t.n])
	} else {
		decoded, st := tape.decode_text_into(doc, val, text_scratch)
		if st != .Ok {
			return .None, false, false
		}
		s = decoded
	}
	switch dk {
	case .None:
		return .None, false, false
	case .Local_Date:
		_, dok := parse_parquet_date_str(s)
		return dk, false, dok
	case .Local_Time:
		_, is_utc, tok := parse_parquet_time_str(s, .Micros)
		return dk, is_utc, tok
	case .Datetime, .Local_Datetime:
		_, tsok := parse_parquet_timestamp_str(s, .Micros)
		return dk, false, tsok
	}
	return .None, false, false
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
	if intrinsics.expect(cur == .None && col.seen, false) {
		return ops_write.Refused{val, .No_Spelling}
	}
	next, ok := tape.widen_number_node(cur, doc, src, val, t, fast_text_num)
	if intrinsics.expect(!ok, false) {
		return ops_write.Refused{val, .No_Spelling}
	}
	if intrinsics.expect(next != cur, false) {
		col.num = next
		col.phys = .Double if next == .Float else .Int64
		col.seen = true
	}
	return nil
}

@(private, require_results)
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
	#partial switch t.kind {
	case .Null:
		col.nullable = true
	case .True, .False:
		if !col.seen {
			col.phys, col.seen = .Boolean, true
		} else if col.phys != .Boolean {
			return ops_write.Refused{val, .No_Spelling}
		}
	case .Number:
		return infer_merge_number(doc, src, val, t, fast_text_num, col)
	case .String, .Plain:
		if !col.seen {
			col.phys, col.is_utf8, col.seen = .Byte_Array, true, true
			if .Dates in doc.flags {
				if dk, tu, dok := infer_node_date_kind(doc, val, text_scratch); dok {
					col.date_kind = dk
					col.time_utc = tu
				}
			}
		} else if col.phys != .Byte_Array || !col.is_utf8 {
			return ops_write.Refused{val, .No_Spelling}
		} else if col.date_kind != .None {
			if .Dates not_in doc.flags {
				col.date_kind = .None
				col.time_utc = false
			} else {
				dk, tu, dok := infer_node_date_kind(doc, val, text_scratch)
				if !dok || dk != col.date_kind || (dk == .Local_Time && tu != col.time_utc) {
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

@(private, require_results)
read_key_into :: #force_inline proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key: tape.Node_Index,
	scratch: ^[dynamic]u8,
) -> (s: string, err: Write_Error) {
	tok := tape.cell_key(r, c) if key == tape.NO_NODE else doc.nodes[key]
	text, st := tape.decode_text_into(doc, tok, scratch)
	if st == .Ok {
		return text, nil
	}
	if st == .Out_Of_Memory {
		return "", runtime.Allocator_Error.Out_Of_Memory
	}
	return "", ops_write.Refused{key if key != tape.NO_NODE else 0, .No_Spelling}
}

// Infers/merges column types across general object rows into `cols` (shared by whole-table and streaming prescan).
@(private, require_results)
infer_object_rows :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	cols: ^[dynamic]Col_Infer,
	row_vals: ^[dynamic]tape.Node_Index,
	rows_seen: ^u64,
	text_scratch: ^[dynamic]u8,
	a: runtime.Allocator,
) -> (has_nested: bool, err: Write_Error) {
	fast_text_num := tape.has_fast_text_numbers(doc)
	// Gather the policy-selected value per column first (`.First`/`.Group` keep the first
	// duplicate, everything else last wins, mirroring `tape.member`) and infer only that
	// occurrence so a dropped duplicate never widens the written schema.
	dups_policy := tape.read_dups(doc.format, .Default) if doc.format != nil else .Last
	keep_first_dup := dups_policy == .First || dups_policy == .Group
	r := tape.Reader{doc = doc}
	for row_at in rows {
		if doc.nodes[row_at].kind != .Object {
			return false, ops_write.Refused{row_at, .Not_A_Table}
		}
		c, p, cerr := tape.children(r, row_at, a)
		if cerr != nil { return false, cerr }
		if p != .Found {
			tape.destroy_children(&c)
			return false, ops_write.Refused{row_at, .Partial}
		}
		if rerr := resize(row_vals, len(cols^)); rerr != nil {
			tape.destroy_children(&c)
			return false, rerr
		}
		for &v in row_vals^ { v = tape.NO_NODE }

		hint := 0
		for {
			key, val, cp := tape.next_child(r, &c)
			if cp == .Missing { break }
			if cp != .Found {
				tape.destroy_children(&c)
				return false, ops_write.Refused{row_at, .Partial}
			}
			kname, kerr := read_key_into(doc, r, c, key, text_scratch)
			if kerr != nil {
				tape.destroy_children(&c)
				return false, kerr
			}

			ci := -1
			if hint < len(cols^) && cols[hint].name == kname {
				ci = hint
				hint += 1
			} else {
				for &existing, j in cols^ {
					if existing.name == kname {
						ci = j
						hint = j + 1
						break
					}
				}
			}
			if ci < 0 {
				name_cp, nerr := strings.clone(kname, a)
				if nerr != nil {
					tape.destroy_children(&c)
					return false, nerr
				}
				if _, aerr := append(cols, Col_Infer{name = name_cp, nullable = rows_seen^ > 0}); aerr != nil {
					delete(name_cp, a)
					tape.destroy_children(&c)
					return false, aerr
				}
				if _, verr := append(row_vals, tape.NO_NODE); verr != nil {
					tape.destroy_children(&c)
					return false, verr
				}
				ci = len(cols^) - 1
				hint = len(cols^)
			}

			if !keep_first_dup || row_vals[ci] == tape.NO_NODE {
				row_vals[ci] = val
			}
		}
		tape.destroy_children(&c)
		for &col, ci in cols^ {
			val := row_vals[ci]
			if val == tape.NO_NODE {
				col.nullable = true
				continue
			}
			infer_cell(doc, doc.src, fast_text_num, val, doc.nodes[val], &col, text_scratch, &has_nested) or_return
			if has_nested { return true, nil }
		}
		rows_seen^ += 1
	}
	return false, nil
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
	fast_text_num := tape.has_fast_text_numbers(doc)
	list := make([dynamic]Col_Infer, 0, len(tab_keys) if tab_tbl != nil else 16, a) or_return
	defer if err != nil || has_nested {
		for c in list { delete(c.name, a) }
		delete(list)
	}

	if tab_tbl != nil && len(rows) > 0 {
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
	} else {
		row_vals := make([dynamic]tape.Node_Index, a)
		defer delete(row_vals)
		rows_seen := u64(0)
		has_nested = infer_object_rows(doc, rows, &list, &row_vals, &rows_seen, text_scratch, a) or_return
		if has_nested { return nil, true, nil }
	}

	// Columns that saw only nulls default to optional `INT32` (Parquet has no physical null type).
	for &col in list {
		if !col.seen {
			col.phys = .Int32
			col.nullable = true
		}
	}
	shrink(&list)
	return list[:], false, nil
}
