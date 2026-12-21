package sheet

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"
import ops_write "stury:lib/ops/write"

// Collects tabular sheets and column headers from a `tape.Document` for XLSX/ODS writing,
// including an O(ncols) fast path for fixed-width `Tabular_Ext` tables.

@(private = "file", require_results)
decode_key_text_owned :: proc(
	doc: ^tape.Document,
	r: tape.Reader,
	c: tape.Children,
	key_n: tape.Node_Index,
	ref_node: tape.Node_Index,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> (s: string, err: Write_Error) {
	decoded := decode_key_text_temp(doc, r, c, key_n, ref_node, scratch) or_return
	cloned, cerr := strings.clone(decoded, allocator)
	if cerr != nil { return "", cerr }
	return cloned, nil
}

@(private = "file", require_results)
object_is_workbook :: proc(doc: ^tape.Document, r: tape.Reader, node: tape.Node_Index, allocator: runtime.Allocator) -> (is_wb: bool, err: Write_Error) {
	c, p, cerr := tape.children(r, node, allocator)
	if cerr != nil { return false, cerr }
	if p != .Found { return false, ops_write.Refused{node, .Partial} }
	defer tape.destroy_children(&c)

	count := 0
	for {
		_, val, cp := tape.next_child(r, &c)
		if cp == .Missing { break }
		if cp != .Found { return false, ops_write.Refused{node, .Partial} }
		count += 1
		if doc.nodes[val].kind != .Array {
			return false, nil
		}
	}
	return count > 0, nil
}

@(private, require_results)
collect_write_sheets :: proc(
	doc: ^tape.Document,
	root: tape.Node_Index,
	default_name: string,
	sort_keys: bool,
	sheets: ^[dynamic]Write_Sheet,
	allocator: runtime.Allocator,
) -> Write_Error {
	rn := doc.nodes[root]
	r := tape.Reader{doc = doc}
	scratch, scerr := make([dynamic]u8, 0, 256, allocator)
	if scerr != nil { return scerr }
	defer delete(scratch)

	target := root
	known_workbook := false
	if rn.kind == .Array {
		if rn.spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{root, .Partial}
		}
		// Unwrap a slurped single-element multi-sheet workbook `[{"S1":[...],"S2":[...]}]`
		// when the sole element is a non-empty object whose members are all arrays.
		ac, ap, acerr := tape.children(r, root, allocator)
		if acerr != nil { return acerr }
		if ap != .Found { return ops_write.Refused{root, .Partial} }
		_, first_val, p1 := tape.next_child(r, &ac)
		if p1 == .Not_Loaded {
			tape.destroy_children(&ac)
			return ops_write.Refused{root, .Partial}
		}
		is_single_obj := false
		if p1 == .Found {
			_, _, p2 := tape.next_child(r, &ac)
			if p2 == .Not_Loaded {
				tape.destroy_children(&ac)
				return ops_write.Refused{root, .Partial}
			}
			if p2 == .Missing && doc.nodes[first_val].kind == .Object &&
				doc.nodes[first_val].spelling & tape.CONTAINER_PARTIAL == 0 {
				is_single_obj = true
			}
		}
		tape.destroy_children(&ac)

		if is_single_obj {
			if object_is_workbook(doc, r, first_val, allocator) or_return {
				target = first_val
				rn = doc.nodes[target]
				known_workbook = true
			}
		}
	}

	if rn.kind == .Array {
		ws := Write_Sheet{
			name    = strings.clone(default_name, allocator) or_return,
			headers = make([dynamic]string, allocator),
			rows    = make([dynamic]tape.Node_Index, allocator),
		}
		if err := collect_table_array(doc, target, sort_keys, &ws, &scratch, allocator); err != nil {
			write_sheet_destroy(&ws, allocator)
			return err
		}
		if _, aerr := append(sheets, ws); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		return nil
	}

	if rn.kind == .Object {
		// Check whether every member is an `.Array` (multi-sheet workbook) vs a single object row.
		is_workbook := known_workbook || (object_is_workbook(doc, r, target, allocator) or_return)

		if is_workbook {
			c2, p2, cerr2 := tape.children(r, target, allocator)
			if cerr2 != nil { return cerr2 }
			if p2 != .Found { return ops_write.Refused{target, .Partial} }
			defer tape.destroy_children(&c2)

			for {
				key_n, val, cp := tape.next_child(r, &c2)
				if cp == .Missing { break }
				if cp != .Found { return ops_write.Refused{target, .Partial} }
				sname := decode_key_text_owned(doc, r, c2, key_n, val, &scratch, allocator) or_return
				if len(sname) == 0 {
					delete(sname, allocator)
					return ops_write.Refused{key_n, .No_Spelling}
				}
				ws := Write_Sheet{
					name    = sname,
					headers = make([dynamic]string, allocator),
					rows    = make([dynamic]tape.Node_Index, allocator),
				}
				if err := collect_table_array(doc, val, sort_keys, &ws, &scratch, allocator); err != nil {
					write_sheet_destroy(&ws, allocator)
					return err
				}
				if _, aerr := append(sheets, ws); aerr != nil {
					write_sheet_destroy(&ws, allocator)
					return aerr
				}
			}
			return nil
		}

		// Single object row (e.g. `Columnar_Writer` with 1 emitted object).
		ws := Write_Sheet{
			name    = strings.clone(default_name, allocator) or_return,
			kind    = .Objects,
			headers = make([dynamic]string, allocator),
			rows    = make([dynamic]tape.Node_Index, allocator),
		}
		if _, aerr := append(&ws.rows, target); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		if err := collect_object_headers(doc, ws.rows[:], sort_keys, &ws.headers, &ws.has_dup_headers, &scratch, allocator); err != nil {
			write_sheet_destroy(&ws, allocator)
			return err
		}
		if _, aerr := append(sheets, ws); aerr != nil {
			write_sheet_destroy(&ws, allocator)
			return aerr
		}
		return nil
	}

	return ops_write.Refused{root, .Not_A_Table}
}

// Attempts O(ncols) tabular fast path when `arr_node` is a fixed-width `Tabular_Ext` table with unique keys.
@(private = "file", require_results)
try_collect_tabular :: proc(
	doc: ^tape.Document,
	arr_node: tape.Node_Index,
	sort_keys: bool,
	ws: ^Write_Sheet,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> (matched: bool, err: Write_Error) {
	if sort_keys {
		return false, nil
	}
	tbl, keys, found := tape.find_unique_table(doc, arr_node)
	if !found {
		return false, nil
	}
	r := tape.Reader{doc = doc}
	nrows, p, lerr := tape.length(r, arr_node, allocator)
	if lerr != nil { return false, lerr }
	if p != .Found { return false, ops_write.Refused{arr_node, .Partial} }
	if nrows == 0 {
		ws.kind = .Empty
		return true, nil
	}
	ncols := int(tbl.width)
	if ncols > MAX_SHEET_COLS {
		return false, ops_write.Refused{arr_node, .No_Spelling}
	}
	stride := u64(ncols + 1)
	if u64(tbl.first_row) + u64(nrows) * stride > u64(len(doc.nodes)) {
		return false, nil
	}
	reserve(&ws.headers, ncols) or_return
	for k in keys {
		h := decode_token_text_temp(doc, k, arr_node, scratch) or_return
		cloned := strings.clone(h, allocator) or_return
		if _, aerr := append(&ws.headers, cloned); aerr != nil {
			delete(cloned, allocator)
			return false, aerr
		}
	}
	ws.kind = .Tabular
	ws.first_row = tbl.first_row
	ws.nrows = nrows
	ws.ncols = ncols
	return true, nil
}

@(private = "file", require_results)
collect_table_array :: proc(
	doc: ^tape.Document,
	arr_node: tape.Node_Index,
	sort_keys: bool,
	ws: ^Write_Sheet,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	if doc.nodes[arr_node].spelling & tape.CONTAINER_PARTIAL != 0 {
		return ops_write.Refused{arr_node, .Partial}
	}
	if matched := try_collect_tabular(doc, arr_node, sort_keys, ws, scratch, allocator) or_return; matched {
		return nil
	}

	r := tape.Reader{doc = doc}
	c, p, cerr := tape.children(r, arr_node, allocator)
	if cerr != nil { return cerr }
	if p != .Found { return ops_write.Refused{arr_node, .Partial} }
	defer tape.destroy_children(&c)

	ws.kind = .Empty
	for {
		_, val, cp := tape.next_child(r, &c)
		if cp == .Missing { break }
		if cp != .Found { return ops_write.Refused{arr_node, .Partial} }
		vk := doc.nodes[val].kind
		if vk >= .Array && doc.nodes[val].spelling & tape.CONTAINER_PARTIAL != 0 {
			return ops_write.Refused{val, .Partial}
		}
		if ws.kind == .Empty {
			if vk == .Object {
				ws.kind = .Objects
			} else if vk == .Array {
				ws.kind = .Arrays
			} else {
				return ops_write.Refused{val, .Not_A_Table}
			}
		} else if (ws.kind == .Objects && vk != .Object) || (ws.kind == .Arrays && vk != .Array) {
			return ops_write.Refused{val, .Not_A_Table}
		}
		append(&ws.rows, val) or_return
	}

	if ws.kind == .Objects {
		collect_object_headers(doc, ws.rows[:], sort_keys, &ws.headers, &ws.has_dup_headers, scratch, allocator) or_return
	} else if ws.kind == .Arrays {
		if len(ws.rows) > MAX_SHEET_ROWS {
			return ops_write.Refused{arr_node, .No_Spelling}
		}
		for row_at in ws.rows {
			rc, rp, rcerr := tape.children(r, row_at, allocator)
			if rcerr != nil { return rcerr }
			if rp != .Found { return ops_write.Refused{row_at, .Partial} }
			defer tape.destroy_children(&rc)
			col_count := 0
			for {
				_, cell_n, rcp := tape.next_child(r, &rc)
				if rcp == .Missing { break }
				if rcp != .Found { return ops_write.Refused{row_at, .Partial} }
				if col_count >= MAX_SHEET_COLS {
					return ops_write.Refused{row_at, .No_Spelling}
				}
				validate_scalar_cell(doc, cell_n, scratch) or_return
				col_count += 1
			}
		}
	}
	return nil
}

@(private = "file", require_results)
collect_object_headers :: proc(
	doc: ^tape.Document,
	rows: []tape.Node_Index,
	sort_keys: bool,
	headers: ^[dynamic]string,
	has_dup_headers: ^bool,
	scratch: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> Write_Error {
	r := tape.Reader{doc = doc}
	seen, serr := make(map[string]int, 16, allocator)
	if serr != nil { return serr }
	defer delete(seen)
	hdr_stamp := make([dynamic]int, 0, 16, allocator)
	defer delete(hdr_stamp)
	dup_seen: map[Dup_Col_Key]int
	defer delete(dup_seen)
	row_dup_occ: map[string]int
	defer delete(row_dup_occ)

	for row_at, ri in rows {
		stamp := ri + 1
		if row_dup_occ != nil { clear(&row_dup_occ) }
		c, p, cerr := tape.children(r, row_at, allocator, .Group)
		if cerr != nil { return cerr }
		if p != .Found { return ops_write.Refused{row_at, .Partial} }
		defer tape.destroy_children(&c)
		for {
			key_n, val_n, cp := tape.next_child(r, &c, .Group)
			if cp == .Missing { break }
			if cp != .Found { return ops_write.Refused{row_at, .Partial} }
			kstr := decode_key_text_temp(doc, r, c, key_n, row_at, scratch) or_return
			// Lookup and clone `kstr` BEFORE `validate_scalar_cell` so decoding a string value
			// never clobbers or reallocates `scratch` behind `kstr` (G078-F01).
			if ci, exists := seen[kstr]; !exists {
				if len(headers) >= MAX_SHEET_COLS {
					return ops_write.Refused{row_at, .No_Spelling}
				}
				if rerr := reserve(&seen, len(headers) + 1); rerr != nil {
					return rerr
				}
				cloned, clerr := strings.clone(kstr, allocator)
				if clerr != nil { return clerr }
				idx := len(headers)
				if _, aerr := append(headers, cloned); aerr != nil {
					delete(cloned, allocator)
					return aerr
				}
				append(&hdr_stamp, stamp) or_return
				seen[cloned] = idx
			} else if hdr_stamp[ci] != stamp {
				hdr_stamp[ci] = stamp
			} else {
				// Duplicate key within the same object row: keep a separate column (G078-F03).
				if row_dup_occ == nil {
					row_dup_occ = make(map[string]int, 4, allocator) or_return
				}
				if dup_seen == nil {
					dup_seen = make(map[Dup_Col_Key]int, 4, allocator) or_return
				}
				stable_k := headers[ci]
				occ := row_dup_occ[stable_k] + 1
				row_dup_occ[stable_k] = occ
				dk := Dup_Col_Key{name = stable_k, occ = occ}
				if _, dex := dup_seen[dk]; !dex {
					if len(headers) >= MAX_SHEET_COLS {
						return ops_write.Refused{row_at, .No_Spelling}
					}
					cloned, clerr := strings.clone(stable_k, allocator)
					if clerr != nil { return clerr }
					idx := len(headers)
					if _, aerr := append(headers, cloned); aerr != nil {
						delete(cloned, allocator)
						return aerr
					}
					append(&hdr_stamp, stamp) or_return
					dup_seen[Dup_Col_Key{name = cloned, occ = occ}] = idx
					has_dup_headers^ = true
				}
			}
			validate_scalar_cell(doc, val_n, scratch) or_return
		}
	}
	if sort_keys && len(headers) > 1 {
		base_sort.ordered(headers[:])
	}
	return nil
}
