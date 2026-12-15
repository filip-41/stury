package sheet

import "base:runtime"
import "core:math"
import "core:slice"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/edit"
import ops_write "stury:lib/ops/write"

// Bounded surgical `.xlsx` / `.xlsm` / `.ods` editing over `edit.Overlay`.
// Untouched ZIP members are copied raw without re-deflation (`zip_writer_copy_entry`), untouched
// XML outside spliced spans stays byte-identical, XLSX dirty commits invalidate `calcChain.xml` /
// `fullCalcOnLoad="1"` / pivot caches, and ODS commits enforce ODF 1.2 §3.3 (`mimetype` first, STORE, no extra).

@(private = "file")
SHEET_NO_ARCHIVE_MSG :: "spreadsheet edit requires a document built from an .xlsx/.xlsm/.ods archive"

@(require_results, optimization_mode = "favor_size")
commit :: proc(
	ov: ^edit.Overlay,
	spec := Spec.Xlsx,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	if ov == nil || ov.base == nil {
		return {}, edit.refuse(.No_Document, "overlay requires a built document")
	}
	if ov.base.ext == nil || len(ov.base.ext.sheet.archive) == 0 || len(ov.base.ext.sheet.meta) == 0 {
		return {}, edit.refuse(.Unsupported, SHEET_NO_ARCHIVE_MSG)
	}
	switch spec {
	case .Xlsx: return commit_xlsx(ov, opts, allocator)
	case .Ods:  return commit_ods(ov, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(require_results, optimization_mode = "favor_size")
commit_document :: proc(
	ov: ^edit.Overlay,
	spec := Spec.Xlsx,
	opts := edit.Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, res: edit.Commit_Result, err: edit.Error) {
	if spec > max(Spec) {
		return {}, {}, tape.Bad_Option{"spec"}
	}
	res = commit(ov, spec, opts, allocator) or_return
	defer if err != nil {
		edit.destroy_commit_result(&res)
	}

	sm_view, sm_ok := tape.sheet_map_view(&ov.base.ext.sheet)
	if !sm_ok {
		return {}, {}, edit.refuse(.Unsupported, SHEET_NO_ARCHIVE_MSG)
	}
	sopts := sheet_options_from_map(&sm_view)
	build_opts := Options{
		budget   = opts.budget,
		format   = sopts,
		tolerate = {.Invalid_Utf8} if .Tolerated in ov.base.flags else {},
	}
	d, berr := build(res.bytes, spec, build_opts, allocator)
	if berr != nil {
		#partial switch e in berr {
		case tape.Fault:               return {}, {}, e
		case tape.Exceeded:            return {}, {}, e
		case tape.Bad_Option:          return {}, {}, e
		case runtime.Allocator_Error:  return {}, {}, e
		}
		return {}, {}, edit.refuse(.Invalid_Result, "patched spreadsheet failed rebuild")
	}
	if opts.own_src {
		if tape.adopt_src(&d, res.bytes) {
			res.bytes = nil
		} else {
			tape.clear_borrowed_archive(&d, res.bytes)
		}
	} else {
		tape.clear_borrowed_archive(&d, res.bytes)
	}
	return d, res, nil
}

@(private = "file")
sm_str :: #force_inline proc "contextless" (sm: ^tape.Sheet_Map_View, lo, n: u32) -> string #no_bounds_check {
	if n == 0 {
		return ""
	}
	return string(sm.bytes[lo:][:n])
}

@(private = "file", optimization_mode = "favor_size")
sheet_options_from_map :: proc "contextless" (sm: ^tape.Sheet_Map_View) -> Sheet_Options {
	flags: Sheet_Flags
	if .Skip_Hidden_Sheets in sm.flags { flags += {.Skip_Hidden_Sheets} }
	if .Skip_Hidden_Rows in sm.flags   { flags += {.Skip_Hidden_Rows} }
	if .Skip_Hidden_Cols in sm.flags   { flags += {.Skip_Hidden_Cols} }
	return Sheet_Options{
		sheet      = sm_str(sm, sm.selector_lo, sm.selector_n),
		header_row = sm.header_row,
		no_header  = .No_Header in sm.flags,
		all_sheets = .All_Sheets in sm.flags,
		flags      = flags,
		selector   = sm.selector,
	}
}

@(private = "file")
entry_phys_col :: #force_inline proc "contextless" (sm: ^tape.Sheet_Map_View, entry: ^tape.Sheet_Map_Entry, ci: int) -> u32 #no_bounds_check {
	if ci >= 0 && u32(ci) < entry.col_n {
		return sm.col_map[entry.col_lo + u32(ci)]
	}
	return entry.col_offset + u32(ci)
}

@(private = "file", optimization_mode = "favor_size")
find_sheet_formula :: proc "contextless" (formulas: []tape.Sheet_Formula, row_num, col: u32) -> (tape.Sheet_Formula, bool) {
	lo, hi := 0, len(formulas)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		f := formulas[mid]
		if f.row_num < row_num || (f.row_num == row_num && f.col < col) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(formulas) && formulas[lo].row_num == row_num && formulas[lo].col == col {
		return formulas[lo], true
	}
	return {}, false
}

@(private = "file", optimization_mode = "favor_size")
sheet_row_has_formula :: proc "contextless" (formulas: []tape.Sheet_Formula, row_num: u32) -> (has_any, has_master: bool) {
	lo, hi := 0, len(formulas)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if formulas[mid].row_num < row_num {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	for i := lo; i < len(formulas) && formulas[i].row_num == row_num; i += 1 {
		has_any = true
		if (.Shared_Master in formulas[i].flags) || (.Array_Master in formulas[i].flags) || (.Array_Slave in formulas[i].flags) {
			has_master = true
		}
	}
	return has_any, has_master
}

@(private, optimization_mode = "favor_size")
sheet_row_overlaps_merge :: proc "contextless" (merges: []tape.Sheet_Merge, row_num: u32) -> bool {
	for m in merges {
		if row_num >= m.row_lo && row_num <= m.row_hi {
			return true
		}
	}
	return false
}

@(private = "file", optimization_mode = "favor_size")
date_kind_from_tag_name :: proc "contextless" (tag: string) -> tape.Date_Kind {
	for name, dk in tape.DATE_NAMES {
		if dk != .None && name == tag {
			return dk
		}
	}
	return .None
}

@(private = "file", optimization_mode = "favor_size")
extract_base_cell_val :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	tag_override: tape.Date_Kind,
	has_tag_override: bool,
	str_pool: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (val: Cell_Write_Val, err: edit.Error) {
	if at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return {kind = .Clear}, nil
	}
	tok := doc.nodes[at]
	#partial switch tok.kind {
	case .Null:
		return {kind = .Clear}, nil
	case .True:
		return {kind = .Bool, b = true}, nil
	case .False:
		return {kind = .Bool, b = false}, nil
	case .Number:
		num := number_value(doc.src, tok)
		switch num.kind {
		case .Int:   return {kind = .Int, i = i64(num.bits)}, nil
		case .Uint:
			if num.bits <= u64(max(i64)) {
				return {kind = .Int, i = i64(num.bits)}, nil
			}
			return {kind = .Float, f = f64(num.bits)}, nil
		case .Float:
			fv := transmute(f64)num.bits
			if math.is_nan(fv) || math.is_inf(fv, 0) {
				return {}, edit.refuse(.Unspellable_Value, "non-finite float cannot be written to spreadsheet")
			}
			return {kind = .Float, f = fv}, nil
		case .Wide:
			return {}, edit.refuse(.Unspellable_Value, "number out of range for spreadsheet")
		}
	case .String:
		tmp := edit.decode_node_text_tmp(doc, at, allocator) or_return
		defer edit.free_tmp_text(tmp, allocator)
		if xml_has_illegal_ctrl(tmp.text) {
			return {}, edit.refuse(.Unspellable_Value, "string contains illegal XML 1.0 control characters")
		}
		cp := strings.clone(tmp.text, allocator) or_return
		if _, aerr := append(str_pool, cp); aerr != nil {
			delete(cp, allocator)
			return {}, aerr
		}
		dk := tag_override if has_tag_override else tape.date_kind(doc, at)
		if dk != .None {
			return {kind = .Date, s = cp, date_kind = dk}, nil
		}
		return {kind = .String, s = cp}, nil
	case .Array, .Object:
		return {}, edit.refuse(.Unspellable_Value, "spreadsheet cell must be a scalar value")
	}
	return {}, edit.refuse(.Unspellable_Value, "unsupported spreadsheet cell value")
}

@(private = "file", optimization_mode = "favor_size")
strip_formula_prefix :: proc "contextless" (raw: string) -> string {
	s := strip_ods_formula_ns(raw)
	if len(s) > 0 && s[0] == '=' {
		s = s[1:]
	}
	return s
}

@(private, optimization_mode = "favor_size")
extract_cell_patch :: proc(
	ov: ^edit.Overlay,
	h: edit.Handle,
	row_num: u32,
	col: u32,
	is_appended: bool,
	str_pool: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (cp: Cell_Patch, err: edit.Error) {
	cp = Cell_Patch{row_num = row_num, col = col}
	if h == edit.NO_HANDLE {
		cp.val_edited = true
		cp.val = {kind = .Clear}
		return cp, nil
	}
	if edit.node_kind(ov, h) >= .Array {
		return {}, edit.refuse(.Unspellable_Value, "spreadsheet cell must be a scalar value")
	}
	n, ok := edit.get_node(ov, h)
	if !ok {
		return {}, edit.refuse(.Bad_Handle, "invalid edit handle")
	}

	tag_override := tape.Date_Kind.None
	has_tag_override := false
	for f in n.facts {
		#partial switch f.kind {
		case .Tag:
			if f.deleted || len(f.values) == 0 {
				has_tag_override = true
				tag_override = .None
			} else if dk := date_kind_from_tag_name(f.values[0]); dk != .None {
				has_tag_override = true
				tag_override = dk
			} else {
				return {}, edit.refuse(.Fact_No_Place, "spreadsheet cells only support native date tags")
			}
		case .Formula:
			if f.deleted || len(f.values) == 0 {
				cp.formula_kind = .Delete
			} else {
				raw := f.values[0]
				if xml_has_illegal_ctrl(raw) {
					return {}, edit.refuse(.Unspellable_Value, "formula contains illegal XML 1.0 control characters")
				}
				body := strip_formula_prefix(raw)
				if len(body) == 0 {
					return {}, edit.refuse(.Unspellable_Value, "formula cannot be empty")
				}
				cp.formula_kind = .Set
				cp.formula_text = body
			}
		case .Comment:
			if f.deleted || len(f.values) == 0 {
				cp.comment_kind = .Delete
			} else if len(f.values) == 1 {
				if xml_has_illegal_ctrl(f.values[0]) {
					return {}, edit.refuse(.Unspellable_Value, "comment contains illegal XML 1.0 control characters")
				}
				cp.comment_kind = .Set
				cp.comment_text = f.values[0]
			} else {
				for line in f.values {
					if xml_has_illegal_ctrl(line) {
						return {}, edit.refuse(.Unspellable_Value, "comment contains illegal XML 1.0 control characters")
					}
				}
				joined := strings.join(f.values, "\n", allocator) or_return
				if _, aerr := append(str_pool, joined); aerr != nil {
					delete(joined, allocator)
					return {}, aerr
				}
				cp.comment_kind = .Set
				cp.comment_text = joined
			}
		case:
			return {}, edit.refuse(.Fact_No_Place, "fact edits are unsupported on spreadsheet cells")
		}
	}

	val_changed := is_appended || has_tag_override || (n.state == .Replaced && !(n.val.kind == .Base_Ref && n.val.base_ref == n.base))
	cp.val_edited = val_changed
	if !val_changed && cp.formula_kind != .Delete {
		return cp, nil
	}

	if n.state == .Replaced {
		switch n.val.kind {
		case .Null:
			cp.val = {kind = .Clear}
			if is_appended && cp.formula_kind == .Set {
				cp.val_edited = false
			}
		case .True:
			cp.val = {kind = .Bool, b = true}
		case .False:
			cp.val = {kind = .Bool, b = false}
		case .Int:
			cp.val = {kind = .Int, i = n.val.i}
		case .Uint:
			if n.val.u <= u64(max(i64)) {
				cp.val = {kind = .Int, i = i64(n.val.u)}
			} else {
				cp.val = {kind = .Float, f = f64(n.val.u)}
			}
		case .Float:
			if math.is_nan(n.val.f) || math.is_inf(n.val.f, 0) {
				return {}, edit.refuse(.Unspellable_Value, "non-finite float cannot be written to spreadsheet")
			}
			cp.val = {kind = .Float, f = n.val.f}
		case .Number_Text:
			c, pok := parse_sheet_number(n.val.text)
			if !pok {
				return {}, edit.refuse(.Unspellable_Value, "invalid number for spreadsheet cell")
			}
			if c.kind == .Int {
				cp.val = {kind = .Int, i = c.val.i}
			} else {
				cp.val = {kind = .Float, f = c.val.f}
			}
		case .String:
			if xml_has_illegal_ctrl(n.val.text) {
				return {}, edit.refuse(.Unspellable_Value, "string contains illegal XML 1.0 control characters")
			}
			if has_tag_override && tag_override != .None {
				cp.val = {kind = .Date, s = n.val.text, date_kind = tag_override}
			} else {
				cp.val = {kind = .String, s = n.val.text}
			}
		case .Base_Ref:
			cp.val = extract_base_cell_val(ov.base, n.val.base_ref, tag_override, has_tag_override, str_pool, allocator) or_return
		case .None, .Bytes, .Raw, .Array, .Object:
			return {}, edit.refuse(.Unspellable_Value, "spreadsheet cell must be a scalar value")
		}
		return cp, nil
	}
	cp.val = extract_base_cell_val(ov.base, edit.node_base_container(n), tag_override, has_tag_override, str_pool, allocator) or_return
	return cp, nil
}

@(private = "file", optimization_mode = "favor_size")
collect_sheet_headers :: proc(
	doc: ^tape.Document,
	sm: ^tape.Sheet_Map_View,
	sheet_node: tape.Node_Index,
	entry: ^tape.Sheet_Map_Entry,
	headers: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	_, _ = doc, sheet_node
	clear(headers)
	if .No_Header in sm.flags {
		return nil
	}
	if entry.header_n > 0 {
		for h in sm.headers[entry.header_lo:][:entry.header_n] {
			cp := strings.clone(sm_str(sm, h.lo, h.n), allocator) or_return
			if _, aerr := append(headers, cp); aerr != nil {
				delete(cp, allocator)
				return aerr
			}
		}
	}
	return nil
}

@(private = "file", optimization_mode = "favor_size")
handle_is_dirty :: proc(ov: ^edit.Overlay, h: edit.Handle) -> bool {
	if h == edit.NO_HANDLE {
		return false
	}
	n, ok := edit.get_node(ov, h)
	if !ok {
		return false
	}
	return n.state != .Ancestor || n.has_edits || len(n.facts) > 0
}

@(private = "file", optimization_mode = "favor_size")
plan_sheet_edits :: proc(
	ov: ^edit.Overlay,
	sm: ^tape.Sheet_Map_View,
	sheet_h: edit.Handle,
	sheet_node: tape.Node_Index,
	entry: ^tape.Sheet_Map_Entry,
	opts: edit.Options,
	plan: ^Sheet_Patch_Plan,
	str_pool: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	if !handle_is_dirty(ov, sheet_h) {
		return nil
	}
	sn, sok := edit.get_node(ov, sheet_h)
	if !sok {
		return edit.refuse(.Bad_Handle, "invalid sheet handle")
	}
	if len(sn.facts) > 0 {
		return edit.refuse(.Fact_No_Place, "fact edits are unsupported on worksheets")
	}
	if edit.node_kind(ov, sheet_h) != .Array {
		return edit.refuse(.Root_Shape, "worksheet value must remain an array of rows")
	}

	elems := edit.effective_elements(ov, sheet_h, allocator) or_return
	defer delete(elems, allocator)

	n_base := int(entry.row_n)
	row_nums := sm.row_nums[entry.row_lo:][:entry.row_n]
	formulas := sm.formulas[entry.formula_lo:][:entry.formula_n]
	merges := sm.merges[entry.merge_lo:][:entry.merge_n]
	no_header := .No_Header in sm.flags
	skip_hidden_cols := .Skip_Hidden_Cols in sm.flags

	// Enforce row policy:
	// - Surviving base rows must stay in strictly increasing order (`base_idx` ascending).
	// - No mid-sheet inserts (any inserted rows must be strictly trailing).
	// - Cannot simultaneously delete and append rows in the same commit.
	// - Mid-sheet row deletes (compacting later rows upward) are allowed on safe plain sheets
	//   (whole-sheet selector, no Excel Table, no formulas, no merges, no `--skip-hidden-rows`).
	kept_base := 0
	last_base_idx := -1
	for el in elems {
		if el.is_inserted {
			break
		}
		if el.base_idx <= last_base_idx || el.base_idx >= n_base {
			return edit.refuse(.Bad_Order, "mid-sheet row insert or reorder is unsupported in surgical spreadsheet edit")
		}
		last_base_idx = el.base_idx
		kept_base += 1
	}
	for i in kept_base ..< len(elems) {
		if !elems[i].is_inserted {
			return edit.refuse(.Bad_Order, "mid-sheet row insert or reorder is unsupported in surgical spreadsheet edit")
		}
	}
	// If rows were deleted AND new rows were appended in the same commit, refuse to avoid ambiguous row reuse.
	if kept_base < n_base && len(elems) > kept_base {
		return edit.refuse(.Bad_Order, "cannot simultaneously delete and append rows in surgical spreadsheet edit")
	}
	has_mid_delete := kept_base > 0 && elems[kept_base - 1].base_idx != kept_base - 1
	if has_mid_delete {
		if sm.selector != .Sheet || entry.table_target_n > 0 || len(formulas) > 0 || len(merges) > 0 || (.Skip_Hidden_Rows in sm.flags) {
			return edit.refuse(.Bad_Order, "mid-sheet row delete is unsupported when worksheet has formulas, merges, tables, or range/hidden-row filters")
		}
		plan.compact_deleted_rows = true
	}

	// 1. Deleted base rows (trailing or safe mid-sheet).
	{
		ki := 0
		for j in 0 ..< n_base {
			if ki < kept_base && elems[ki].base_idx == j {
				ki += 1
				continue
			}
			rnum := row_nums[j]
			if entry.table_target_n > 0 {
				return edit.refuse(.Invalid_Result, "cannot delete rows inside an Excel Table")
			}
			if sheet_row_overlaps_merge(merges, rnum) {
				return edit.refuse(.Invalid_Result, "cannot delete row overlapping a merged cell range")
			}
			if has_f, has_m := sheet_row_has_formula(formulas, rnum); has_f {
				if has_m {
					return edit.refuse(.Invalid_Result, "cannot delete row containing a shared-formula master or array-formula cell")
				}
				if !opts.overwrite_formulas {
					return edit.refuse(.Formula_Cell, "cannot delete row containing formula cells")
				}
			}
			append(&plan.deleted_rows, rnum) or_return
		}
	}

	// Collect headers if headed mode.
	headers := make([dynamic]string, allocator)
	defer {
		for hs in headers { delete(hs, allocator) }
		delete(headers)
	}
	if !no_header {
		collect_sheet_headers(ov.base, sm, sheet_node, entry, &headers, allocator) or_return
	}
	orig_ncols := len(headers)
	can_add_cols := !no_header && entry.table_target_n == 0 && !skip_hidden_cols && (.Skip_Hidden_Rows not_in sm.flags) && entry.header_row_num > 0 && !sheet_row_overlaps_merge(merges, entry.header_row_num)
	col_map: map[string]int
	defer delete(col_map)
	if !no_header && len(headers) > 16 {
		col_map = make(map[string]int, len(headers), allocator)
		// Last-wins matches the spreadsheet reader's default `.Last` duplicate-header policy.
		for hname, ci in headers {
			col_map[hname] = ci
		}
	}
	find_header_col :: proc "contextless" (headers: []string, col_map: ^map[string]int, key: string) -> int {
		if len(headers) > 16 {
			if ci, ok := col_map^[key]; ok {
				return ci
			}
			return -1
		}
		#reverse for hname, ci in headers {
			if hname == key {
				return ci
			}
		}
		return -1
	}
	add_new_header_col :: proc(
		can_add: bool,
		sm: ^tape.Sheet_Map_View,
		entry: ^tape.Sheet_Map_Entry,
		key: string,
		headers: ^[dynamic]string,
		col_map: ^map[string]int,
		plan: ^Sheet_Patch_Plan,
		str_pool: ^[dynamic]string,
		allocator: runtime.Allocator,
	) -> (col_idx: int, err: edit.Error) {
		if !can_add {
			return -1, edit.refuse(.Bad_Name, "adding new columns is unsupported on this spreadsheet target")
		}
		if xml_has_illegal_ctrl(key) {
			return -1, edit.refuse(.Unspellable_Value, "column header contains illegal XML 1.0 control characters")
		}
		col_idx = len(headers^)
		if col_idx >= MAX_SHEET_COLS || (entry.col_limit > 0 && u32(col_idx) >= entry.col_limit) {
			return -1, edit.refuse(.Bad_Position, "new column exceeds selected spreadsheet width")
		}
		pcol := entry_phys_col(sm, entry, col_idx)
		if pcol >= u32(MAX_SHEET_COLS) {
			return -1, edit.refuse(.Bad_Position, "new column exceeds spreadsheet column limit")
		}
		h_copy := strings.clone(key, allocator) or_return
		if _, aerr := append(headers, h_copy); aerr != nil {
			delete(h_copy, allocator)
			return -1, aerr
		}
		pool_copy := strings.clone(key, allocator) or_return
		if _, aerr := append(str_pool, pool_copy); aerr != nil {
			delete(pool_copy, allocator)
			return -1, aerr
		}
		if len(headers^) > 16 {
			if len(col_map^) == 0 {
				col_map^ = make(map[string]int, len(headers^), allocator)
				for hn, ci in headers^ {
					col_map^[hn] = ci
				}
			} else {
				reserve(col_map, len(headers^)) or_return
				col_map^[h_copy] = col_idx
			}
		}
		append(&plan.cell_edits, Cell_Patch{
			row_num    = entry.header_row_num,
			col        = pcol,
			val_edited = true,
			val        = {kind = .String, s = pool_copy},
		}) or_return
		return col_idx, nil
	}

	// 2. Updates / clears / inserts on surviving rows (`0 ..< kept_base`).
	for i in 0 ..< kept_base {
		el := elems[i]
		if !handle_is_dirty(ov, el.handle) {
			continue
		}
		rn, rok := edit.get_node(ov, el.handle)
		if !rok {
			return edit.refuse(.Bad_Handle, "invalid row handle")
		}
		if len(rn.facts) > 0 {
			return edit.refuse(.Fact_No_Place, "fact edits are unsupported on spreadsheet rows")
		}
		rnum := row_nums[el.base_idx]

		if no_header {
			if edit.node_kind(ov, el.handle) != .Array {
				return edit.refuse(.Wrong_Container, "headerless worksheet row must be an array")
			}
			base_row_n := el.base
			orig_cols := 0
			if base_row_n != tape.NO_NODE && uint(base_row_n) < uint(len(ov.base.nodes)) {
				orig_cols = tape.child_count(ov.base, base_row_n, ov.base.nodes[base_row_n])
			}
			row_elems := edit.effective_elements(ov, el.handle, allocator) or_return
			defer delete(row_elems, allocator)

			c_kept := 0
			for cel, ci in row_elems {
				if cel.is_inserted { break }
				if cel.base_idx != ci {
					return edit.refuse(.Bad_Order, "mid-row cell insert, delete, or reorder is unsupported in surgical spreadsheet edit")
				}
				c_kept += 1
			}
			for ci in c_kept ..< len(row_elems) {
				if !row_elems[ci].is_inserted {
					return edit.refuse(.Bad_Order, "mid-row cell insert, delete, or reorder is unsupported in surgical spreadsheet edit")
				}
			}
			// Cleared trailing cells (only columns past the new effective row length).
			for ci in len(row_elems) ..< orig_cols {
				pcol := entry_phys_col(sm, entry, ci)
				append(&plan.cell_edits, Cell_Patch{row_num = rnum, col = pcol, val_edited = true, val = {kind = .Clear}}) or_return
			}
			// Updated existing cells.
			for ci in 0 ..< c_kept {
				cel := row_elems[ci]
				if !handle_is_dirty(ov, cel.handle) {
					continue
				}
				pcol := entry_phys_col(sm, entry, ci)
				cp := extract_cell_patch(ov, cel.handle, rnum, pcol, false, str_pool, allocator) or_return
				append(&plan.cell_edits, cp) or_return
			}
			// Replaced/appended cells at positions `c_kept ..< len(row_elems)`.
			if len(row_elems) > c_kept {
				if skip_hidden_cols && len(row_elems) > orig_cols {
					return edit.refuse(.Invalid_Result, "cannot append cells while --skip-hidden-cols is active")
				}
				for ci in c_kept ..< len(row_elems) {
					if entry.col_limit > 0 && u32(ci) >= entry.col_limit {
						return edit.refuse(.Bad_Position, "cell append exceeds selected table/range width")
					}
					pcol := entry_phys_col(sm, entry, ci)
					cp := extract_cell_patch(ov, row_elems[ci].handle, rnum, pcol, false, str_pool, allocator) or_return
					append(&plan.cell_edits, cp) or_return
				}
			}
			continue
		}

		// Headed mode: row must be an object whose keys match `headers` (or append a new column when safe).
		if edit.node_kind(ov, el.handle) != .Object {
			return edit.refuse(.Wrong_Container, "headed worksheet row must be an object")
		}
		members, owned_keys := edit.effective_members(ov, el.handle, allocator) or_return
		defer edit.destroy_effective_members(members, owned_keys, allocator)

		seen_col := make([dynamic]bool, len(headers), allocator) or_return
		defer delete(seen_col)
		last_col_base := -1
		for m in members {
			if m.renamed {
				return edit.refuse(.Bad_Name, "renaming spreadsheet columns is unsupported in surgical spreadsheet edit")
			}
			if !m.is_inserted {
				if m.base_idx < last_col_base {
					return edit.refuse(.Bad_Order, "reordering spreadsheet columns is unsupported in surgical spreadsheet edit")
				}
				last_col_base = m.base_idx
				if m.base_idx >= 0 && m.base_idx < orig_ncols {
					if seen_col[m.base_idx] {
						return edit.refuse(.Bad_Name, "duplicate column in row")
					}
					seen_col[m.base_idx] = true
					if handle_is_dirty(ov, m.handle) {
						pcol := entry_phys_col(sm, entry, m.base_idx)
						cp := extract_cell_patch(ov, m.handle, rnum, pcol, false, str_pool, allocator) or_return
						append(&plan.cell_edits, cp) or_return
					}
				}
			} else {
				col_idx := find_header_col(headers[:], &col_map, m.key)
				if col_idx < 0 {
					col_idx = add_new_header_col(can_add_cols, sm, entry, m.key, &headers, &col_map, plan, str_pool, allocator) or_return
					resize(&seen_col, len(headers)) or_return
				}
				if seen_col[col_idx] {
					return edit.refuse(.Bad_Name, "duplicate column in row")
				}
				seen_col[col_idx] = true
				pcol := entry_phys_col(sm, entry, col_idx)
				cp := extract_cell_patch(ov, m.handle, rnum, pcol, false, str_pool, allocator) or_return
				append(&plan.cell_edits, cp) or_return
			}
		}
		for ci in 0 ..< orig_ncols {
			if !seen_col[ci] {
				pcol := entry_phys_col(sm, entry, ci)
				append(&plan.cell_edits, Cell_Patch{row_num = rnum, col = pcol, val_edited = true, val = {kind = .Clear}}) or_return
			}
		}
	}

	// 3. Trailing row appends (`kept_base ..< len(elems)`).
	if len(elems) > kept_base {
		if skip_hidden_cols {
			return edit.refuse(.Invalid_Result, "cannot append rows while --skip-hidden-cols is active")
		}
		if entry.table_target_n > 0 && entry.table_totals_rows > 0 {
			return edit.refuse(.Invalid_Result, "cannot append rows to an Excel Table with a totals row")
		}
		last_rnum := u32(0)
		if kept_base > 0 {
			last_rnum = row_nums[elems[kept_base - 1].base_idx]
		} else if entry.header_row_num > 0 {
			last_rnum = entry.header_row_num
		} else if entry.row_lo_bound > 0 {
			last_rnum = entry.row_lo_bound - 1
		}

		for i in kept_base ..< len(elems) {
			if last_rnum >= u32(MAX_SHEET_ROWS) {
				return edit.refuse(.Bad_Position, "appended row exceeds spreadsheet row limit")
			}
			next_rnum := last_rnum + 1
			if (sm.selector == .Range || sm.selector == .Defined_Name) && entry.row_hi_bound > 0 && next_rnum > entry.row_hi_bound {
				return edit.refuse(.Bad_Position, "appended row exceeds selected --range bounds")
			}
			if sheet_row_overlaps_merge(merges, next_rnum) {
				return edit.refuse(.Bad_Position, "cannot append row overlapping a merged cell range")
			}
			last_rnum = next_rnum

			ah := elems[i].handle
			if an, aok := edit.get_node(ov, ah); aok && len(an.facts) > 0 {
				return edit.refuse(.Fact_No_Place, "fact edits are unsupported on appended spreadsheet rows")
			}

			row_cells := make([dynamic]Cell_Patch, allocator)
			defer delete(row_cells)

			if no_header {
				if edit.node_kind(ov, ah) != .Array {
					return edit.refuse(.Wrong_Container, "appended row in headerless sheet must be an array")
				}
				relems := edit.effective_elements(ov, ah, allocator) or_return
				defer delete(relems, allocator)
				for cel, ci in relems {
					if entry.col_limit > 0 && u32(ci) >= entry.col_limit {
						return edit.refuse(.Bad_Position, "appended row exceeds selected table/range width")
					}
					pcol := entry_phys_col(sm, entry, ci)
					cp := extract_cell_patch(ov, cel.handle, next_rnum, pcol, true, str_pool, allocator) or_return
					if cp.val.kind == .Clear && cp.formula_kind != .Set && cp.comment_kind != .Set { continue }
					append(&row_cells, cp) or_return
				}
			} else {
				if edit.node_kind(ov, ah) != .Object {
					return edit.refuse(.Wrong_Container, "appended row in headed sheet must be an object")
				}
				if len(headers) == 0 && !can_add_cols {
					return edit.refuse(.Invalid_Result, "cannot append object row to sheet with no headers")
				}
				members, owned_keys := edit.effective_members(ov, ah, allocator) or_return
				defer edit.destroy_effective_members(members, owned_keys, allocator)
				seen_col := make([dynamic]bool, len(headers), allocator) or_return
				defer delete(seen_col)
				for m in members {
					col_idx := find_header_col(headers[:], &col_map, m.key)
					if col_idx < 0 {
						col_idx = add_new_header_col(can_add_cols, sm, entry, m.key, &headers, &col_map, plan, str_pool, allocator) or_return
						resize(&seen_col, len(headers)) or_return
					}
					if seen_col[col_idx] {
						return edit.refuse(.Bad_Name, "duplicate column in row")
					}
					seen_col[col_idx] = true
					pcol := entry_phys_col(sm, entry, col_idx)
					cp := extract_cell_patch(ov, m.handle, next_rnum, pcol, true, str_pool, allocator) or_return
					if cp.val.kind == .Clear && cp.formula_kind != .Set && cp.comment_kind != .Set { continue }
					append(&row_cells, cp) or_return
				}
				if len(row_cells) > 1 {
					base_sort.by(row_cells[:], proc(a, b: Cell_Patch) -> bool { return a.col < b.col })
				}
			}

			cells_slice, cserr := slice.clone(row_cells[:], allocator)
			if cserr != nil { return cserr }
			if _, aerr := append(&plan.appended_rows, Row_Append_Patch{row_num = next_rnum, cells = cells_slice}); aerr != nil {
				delete(cells_slice, allocator)
				return aerr
			}
		}

		if entry.table_target_n > 0 && last_rnum > 0 {
			plan.table_new_rhi = last_rnum
		}
	}

	// 4. Formula protection guard on every planned cell edit and appended cell.
	// Explicit `.@formula` set/clear is allowed without `--overwrite-formulas`; value-only overwrite
	// still requires `--overwrite-formulas`; shared-formula and CSE array masters always refuse.
	check_formula_guard :: proc(formulas: []tape.Sheet_Formula, ce: Cell_Patch, overwrite_formulas: bool) -> edit.Error {
		if !cell_touches_ws(ce) {
			return nil
		}
		if f, found := find_sheet_formula(formulas, ce.row_num, ce.col); found {
			if .Shared_Master in f.flags {
				return edit.refuse(.Invalid_Result, "cannot overwrite shared-formula master cell")
			}
			if .Array_Master in f.flags {
				return edit.refuse(.Invalid_Result, "cannot overwrite array-formula master cell")
			}
			if .Array_Slave in f.flags {
				return edit.refuse(.Invalid_Result, "cannot overwrite array-formula slave cell")
			}
			if ce.formula_kind == .Keep && ce.val_edited && !overwrite_formulas {
				return edit.refuse(.Formula_Cell, "cannot overwrite formula cell")
			}
		}
		return nil
	}
	for ce in plan.cell_edits {
		check_formula_guard(formulas, ce, opts.overwrite_formulas) or_return
	}
	for ar in plan.appended_rows {
		for ac in ar.cells {
			check_formula_guard(formulas, ac, opts.overwrite_formulas) or_return
		}
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
put_patched_part :: proc(
	patched_parts: ^map[string][]u8,
	name: string,
	data: []u8,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	if prev, has_prev := patched_parts^[name]; has_prev {
		delete(prev, allocator)
		patched_parts^[name] = data
		return nil
	}
	if rerr := reserve(patched_parts, len(patched_parts^) + 1); rerr != nil {
		delete(data, allocator)
		return rerr
	}
	patched_parts^[name] = data
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
extract_zip_part :: proc(
	z: ^Zip_Archive,
	e: ^Zip_Entry,
	buf: ^[dynamic]u8,
	budget: tape.Budget,
	inflated: ^u64,
	err_msg: string,
	allocator: runtime.Allocator,
) -> (data: []u8, err: edit.Error) {
	b, zerr := zip_extract(z, e, buf, budget, inflated, allocator)
	if zerr != nil {
		#partial switch ze in zerr {
		case runtime.Allocator_Error: return nil, ze
		case tape.Exceeded:           return nil, ze
		}
		return nil, edit.refuse(.Invalid_Result, err_msg)
	}
	return b, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
patch_xlsx_sheet_comments :: proc(
	z: ^Zip_Archive,
	sheet_target: string,
	comment_edits: []Cell_Patch,
	patched_parts: ^map[string][]u8,
	added_parts: ^[dynamic]Added_Zip_Part,
	added_overrides: ^[dynamic]Added_Override,
	str_pool: ^[dynamic]string,
	entry_buf: ^[dynamic]u8,
	budget: tape.Budget,
	inflated: ^u64,
	allocator: runtime.Allocator,
) -> (err: edit.Error) {
	if len(comment_edits) == 0 {
		return nil
	}
	rels_path := xlsx_rels_path_for(sheet_target, allocator) or_return
	defer delete(rels_path, allocator)

	comments_target := ""
	defer delete(comments_target, allocator)
	threaded_targets := make([dynamic]string, allocator)
	defer {
		for tt in threaded_targets { delete(tt, allocator) }
		delete(threaded_targets)
	}
	vml_targets := make([dynamic]string, allocator)
	defer {
		for vt in vml_targets { delete(vt, allocator) }
		delete(vml_targets)
	}

	srels_entry, has_srels := zip_find(z, rels_path)
	if has_srels {
		srels_bytes: []u8
		if prev, has_prev := patched_parts^[srels_entry.name]; has_prev {
			srels_bytes = prev
		} else {
			srels_bytes = extract_zip_part(z, srels_entry, entry_buf, budget, inflated, "failed to extract worksheet rels", allocator) or_return
		}
		srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
		defer {
			for sr in srels {
				delete(sr.id, allocator)
				delete(sr.target, allocator)
			}
			delete(srels)
		}
		if _, perr := xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(sheet_target), &srels, 64, true, nil, 0, allocator); perr != nil {
			return edit.refuse(.Invalid_Result, "malformed worksheet rels")
		}
		for sr in srels {
			#partial switch sr.kind {
			case .Comments:
				if len(comments_target) == 0 {
					comments_target = strings.clone(sr.target, allocator) or_return
				}
			case .Threaded_Comments:
				cp := strings.clone(sr.target, allocator) or_return
				if _, aerr := append(&threaded_targets, cp); aerr != nil {
					delete(cp, allocator)
					return aerr
				}
			case .Vml_Drawing:
				cp := strings.clone(sr.target, allocator) or_return
				if _, aerr := append(&vml_targets, cp); aerr != nil {
					delete(cp, allocator)
					return aerr
				}
			}
		}
	}

	// 1. Refuse edits or deletes targeting Excel threaded comments.
	if len(threaded_targets) > 0 {
		threaded_coords := make(map[u64]struct{}, 0, allocator)
		defer delete(threaded_coords)
		for tt in threaded_targets {
			te, has_te := zip_find(z, tt)
			if !has_te {
				continue
			}
			tbytes := extract_zip_part(z, te, entry_buf, budget, inflated, "failed to extract threadedComments XML", allocator) or_return
			items := make([dynamic]Xlsx_Comment_Item, allocator)
			defer {
				for it in items { delete(it.text, allocator) }
				delete(items)
			}
			if _, perr := xlsx_parse_threaded_comments_xml(tbytes, &items, budget, 64, true, nil, 0, allocator); perr != nil {
				if ae, is_ae := perr.(runtime.Allocator_Error); is_ae { return ae }
				if ex, is_ex := perr.(tape.Exceeded); is_ex { return ex }
				return edit.refuse(.Invalid_Result, "malformed threadedComments XML")
			}
			for it in items {
				reserve(&threaded_coords, len(threaded_coords) + 1) or_return
				threaded_coords[(u64(it.row) << 16) | u64(it.col)] = {}
			}
		}
		for ce in comment_edits {
			if ((u64(ce.row_num) << 16) | u64(ce.col)) in threaded_coords {
				return edit.refuse(.Fact_No_Place, "editing or deleting Excel threaded comments is unsupported")
			}
		}
	}

	// 2. Patch existing legacy comments in `xl/commentsN.xml`, or create a brand-new comments part.
	c_entry: ^Zip_Entry
	has_c := false
	if len(comments_target) > 0 {
		c_entry, has_c = zip_find(z, comments_target)
	}
	if !has_c {
		new_comments := make([dynamic]Xlsx_Write_Comment, allocator)
		defer delete(new_comments)
		for ce in comment_edits {
			if ce.comment_kind == .Set {
				append(&new_comments, Xlsx_Write_Comment{col = int(ce.col), row = int(ce.row_num), text = ce.comment_text}) or_return
			}
		}
		if len(new_comments) == 0 {
			return nil
		}

		cpath := pick_unused_zip_part(z, added_parts[:], "xl/comments", ".xml", allocator) or_return
		cxml := make([dynamic]u8, 0, 512, allocator)
		if cerr := xlsx_encode_comments_xml(&cxml, new_comments[:]); cerr != nil {
			delete(cpath, allocator)
			delete(cxml)
			return cerr
		}
		if _, aerr := append(added_parts, Added_Zip_Part{name = cpath, data = cxml[:]}); aerr != nil {
			delete(cpath, allocator)
			delete(cxml)
			return aerr
		}

		ov_part := strings.concatenate({"/", cpath}, allocator) or_return
		if _, aerr := append(str_pool, ov_part); aerr != nil {
			delete(ov_part, allocator)
			return aerr
		}
		append(added_overrides, Added_Override{
			part_name    = ov_part,
			content_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml",
		}) or_return

		rel_target: string
		if xlsx_dir_of(sheet_target) == "xl/worksheets" && strings.has_prefix(cpath, "xl/") {
			rel_target = strings.concatenate({"../", cpath[3:]}, allocator) or_return
		} else {
			rel_target = strings.clone(ov_part, allocator) or_return
		}
		defer delete(rel_target, allocator)

		COMMENTS_REL_TYPE :: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments"
		if has_srels {
			srels_bytes: []u8
			if prev, has_prev := patched_parts^[srels_entry.name]; has_prev {
				srels_bytes = prev
			} else {
				srels_bytes = extract_zip_part(z, srels_entry, entry_buf, budget, inflated, "failed to extract worksheet rels", allocator) or_return
			}
			adds := [1]Added_Rel{{rel_type = COMMENTS_REL_TYPE, target = rel_target}}
			defer delete(adds[0].out_id, allocator)
			rp, rch := xlsx_patch_rels_multi_xml(srels_bytes, false, nil, adds[:], allocator) or_return
			if rch {
				put_patched_part(patched_parts, srels_entry.name, rp, allocator) or_return
			}
		} else {
			rxml := make([dynamic]u8, 0, 256, allocator)
			if rerr := append_str(&rxml,
				`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
				`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
				`<Relationship Id="rId1" Type="` + COMMENTS_REL_TYPE + `" Target="`,
			); rerr != nil {
				delete(rxml)
				return rerr
			}
			if rerr := xml_append_attr_escaped(&rxml, rel_target); rerr != nil {
				delete(rxml)
				return rerr
			}
			if rerr := append_str(&rxml, `"/></Relationships>`); rerr != nil {
				delete(rxml)
				return rerr
			}
			rpath_cp, rperr := strings.clone(rels_path, allocator)
			if rperr != nil {
				delete(rxml)
				return rperr
			}
			if _, aerr := append(added_parts, Added_Zip_Part{name = rpath_cp, data = rxml[:]}); aerr != nil {
				delete(rpath_cp, allocator)
				delete(rxml)
				return aerr
			}
		}
		return nil
	}

	c_bytes: []u8
	if prev, has_prev := patched_parts^[c_entry.name]; has_prev {
		c_bytes = prev
	} else {
		c_bytes = extract_zip_part(z, c_entry, entry_buf, budget, inflated, "failed to extract comments XML", allocator) or_return
	}
	deleted_coords := make([dynamic]Comment_Coord, allocator)
	defer delete(deleted_coords)
	inserted_coords := make([dynamic]Comment_Coord, allocator)
	defer delete(inserted_coords)
	c_patched, c_changed := xlsx_patch_comments_xml(c_bytes, comment_edits, &deleted_coords, &inserted_coords, allocator) or_return
	if c_changed {
		put_patched_part(patched_parts, c_entry.name, c_patched, allocator) or_return
	}

	// 3. Sync legacy VML `<v:shape>` nodes for deleted and newly inserted comments when a VML drawing exists.
	if (len(deleted_coords) > 0 || len(inserted_coords) > 0) && len(vml_targets) > 0 {
		for vt, vi in vml_targets {
			ins_for_vml := inserted_coords[:] if vi == 0 else nil
			if len(deleted_coords) == 0 && len(ins_for_vml) == 0 {
				continue
			}
			v_entry, has_v := zip_find(z, vt)
			if !has_v {
				return edit.refuse(.Invalid_Result, "worksheet VML drawing missing from archive")
			}
			v_bytes: []u8
			if prev, has_prev := patched_parts^[v_entry.name]; has_prev {
				v_bytes = prev
			} else {
				v_bytes = extract_zip_part(z, v_entry, entry_buf, budget, inflated, "failed to extract VML drawing", allocator) or_return
			}
			v_patched, v_changed := xlsx_patch_vml_drawing_xml(v_bytes, deleted_coords[:], ins_for_vml, allocator) or_return
			if v_changed {
				put_patched_part(patched_parts, v_entry.name, v_patched, allocator) or_return
			}
		}
	}
	return nil
}

@(private = "file", optimization_mode = "favor_size")
xlsx_sheet_has_unsafe_compact_rels :: proc(
	z: ^Zip_Archive,
	sheet_target: string,
	entry_buf: ^[dynamic]u8,
	budget: tape.Budget,
	inflated: ^u64,
	allocator: runtime.Allocator,
) -> (unsafe: bool, err: edit.Error) {
	rels_path := xlsx_rels_path_for(sheet_target, allocator) or_return
	defer delete(rels_path, allocator)
	srels_entry, has_srels := zip_find(z, rels_path)
	if !has_srels {
		return false, nil
	}
	srels_bytes := extract_zip_part(z, srels_entry, entry_buf, budget, inflated, "failed to extract worksheet rels", allocator) or_return
	srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
	defer {
		for sr in srels {
			delete(sr.id, allocator)
			delete(sr.target, allocator)
		}
		delete(srels)
	}
	if _, perr := xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(sheet_target), &srels, 64, true, nil, 0, allocator); perr != nil {
		return false, edit.refuse(.Invalid_Result, "malformed worksheet rels")
	}
	for sr in srels {
		#partial switch sr.kind {
		case .Table, .Comments, .Threaded_Comments, .Drawing, .Vml_Drawing, .Pivot_Table, .Hyperlink:
			return true, nil
		}
	}
	return false, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
validate_edit_sheet_name :: proc "contextless" (spec: Spec, name: string) -> edit.Error {
	switch spec {
	case .Xlsx:
		if !xlsx_validate_single_sheet_name(name) {
			return edit.refuse(.Bad_Name, "invalid worksheet name")
		}
	case .Ods:
		if len(name) == 0 || xml_has_illegal_ctrl(name) {
			return edit.refuse(.Bad_Name, "invalid worksheet name")
		}
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
build_sheet_patch_plans :: proc(
	ov: ^edit.Overlay,
	sm: ^tape.Sheet_Map_View,
	spec: Spec,
	opts: edit.Options,
	plans: ^[dynamic]Sheet_Patch_Plan,
	wb_edits: ^Workbook_Edits,
	str_pool: ^[dynamic]string,
	allocator: runtime.Allocator,
) -> (any_changes: bool, err: edit.Error) {
	root_h := ov.root
	if root_h == edit.NO_HANDLE {
		return false, nil
	}

	if .All_Sheets in sm.flags {
		if rn, rok := edit.get_node(ov, root_h); rok && len(rn.facts) > 0 {
			return false, edit.refuse(.Fact_No_Place, "fact edits are unsupported on workbook root")
		}
		if edit.node_kind(ov, root_h) != .Object {
			return false, edit.refuse(.Root_Shape, "workbook root must remain an object in --all-sheets mode")
		}
		members, owned_keys := edit.effective_members(ov, root_h, allocator) or_return
		defer edit.destroy_effective_members(members, owned_keys, allocator)

		if len(members) == 0 {
			return false, edit.refuse(.Invalid_Result, "cannot delete all worksheets from workbook")
		}

		seen_base := make([]bool, len(sm.sheets), allocator) or_return
		defer delete(seen_base, allocator)
		last_base := -1
		saw_inserted := false

		for m in members {
			if m.is_inserted {
				saw_inserted = true
				validate_edit_sheet_name(spec, m.key) or_return
				if mn, mok := edit.get_node(ov, m.handle); mok && len(mn.facts) > 0 {
					return false, edit.refuse(.Fact_No_Place, "fact edits are unsupported on worksheets")
				}
				if edit.node_kind(ov, m.handle) != .Array {
					return false, edit.refuse(.Root_Shape, "added worksheet value must be an array of rows")
				}
				kcp := strings.clone(m.key, allocator) or_return
				if _, aerr := append(str_pool, kcp); aerr != nil {
					delete(kcp, allocator)
					return false, aerr
				}
				append(&wb_edits.adds, Sheet_Add{name = kcp, handle = m.handle}) or_return
				continue
			}

			if saw_inserted {
				return false, edit.refuse(.Bad_Order, "inserting worksheets before existing worksheets is unsupported in surgical spreadsheet edit")
			}
			if m.base_idx < 0 || m.base_idx >= len(sm.sheets) || m.base_idx <= last_base {
				return false, edit.refuse(.Bad_Order, "reordering worksheets is unsupported in surgical spreadsheet edit")
			}
			last_base = m.base_idx
			seen_base[m.base_idx] = true
			entry := &sm.sheets[m.base_idx]
			orig_name := sm_str(sm, entry.name_lo, entry.name_n)
			orig_target := sm_str(sm, entry.target_lo, entry.target_n)

			if m.renamed && m.key != orig_name {
				validate_edit_sheet_name(spec, m.key) or_return
				kcp := strings.clone(m.key, allocator) or_return
				if _, aerr := append(str_pool, kcp); aerr != nil {
					delete(kcp, allocator)
					return false, aerr
				}
				append(&wb_edits.renames, Sheet_Rename{
					old_name = orig_name,
					new_name = kcp,
					target   = orig_target,
				}) or_return
			}

			pl := Sheet_Patch_Plan{
				name           = orig_name,
				target         = orig_target,
				table_target   = sm_str(sm, entry.table_target_lo, entry.table_target_n),
				is_table_slice = entry.table_target_n > 0,
				table_col_lo   = entry.col_offset,
				table_col_hi   = entry.col_offset + entry.col_limit - 1 if entry.col_limit > 0 else max(u32),
				formulas       = sm.formulas[entry.formula_lo:][:entry.formula_n],
				merges         = sm.merges[entry.merge_lo:][:entry.merge_n],
				cell_edits     = make([dynamic]Cell_Patch, allocator),
				deleted_rows   = make([dynamic]u32, allocator),
				appended_rows  = make([dynamic]Row_Append_Patch, allocator),
			}
			plan_err := plan_sheet_edits(ov, sm, m.handle, m.base_val, entry, opts, &pl, str_pool, allocator)
			if plan_err != nil {
				sheet_patch_plan_destroy(&pl, allocator)
				return false, plan_err
			}
			if _, aerr := append(plans, pl); aerr != nil {
				sheet_patch_plan_destroy(&pl, allocator)
				return false, aerr
			}
		}

		for bi in 0 ..< len(sm.sheets) {
			if !seen_base[bi] {
				entry := &sm.sheets[bi]
				append(&wb_edits.deletes, Sheet_Delete{
					name   = sm_str(sm, entry.name_lo, entry.name_n),
					target = sm_str(sm, entry.target_lo, entry.target_n),
				}) or_return
			}
		}
	} else {
		if len(sm.sheets) == 0 {
			return false, edit.refuse(.Unsupported, "no target worksheet mapped for surgical edit")
		}
		entry := &sm.sheets[0]
		pl := Sheet_Patch_Plan{
			name           = sm_str(sm, entry.name_lo, entry.name_n),
			target         = sm_str(sm, entry.target_lo, entry.target_n),
			table_target   = sm_str(sm, entry.table_target_lo, entry.table_target_n),
			is_table_slice = entry.table_target_n > 0,
			table_col_lo   = entry.col_offset,
			table_col_hi   = entry.col_offset + entry.col_limit - 1 if entry.col_limit > 0 else max(u32),
			formulas       = sm.formulas[entry.formula_lo:][:entry.formula_n],
			merges         = sm.merges[entry.merge_lo:][:entry.merge_n],
			cell_edits     = make([dynamic]Cell_Patch, allocator),
			deleted_rows   = make([dynamic]u32, allocator),
			appended_rows  = make([dynamic]Row_Append_Patch, allocator),
		}
		plan_err := plan_sheet_edits(ov, sm, root_h, tape.ROOT, entry, opts, &pl, str_pool, allocator)
		if plan_err != nil {
			sheet_patch_plan_destroy(&pl, allocator)
			return false, plan_err
		}
		if _, aerr := append(plans, pl); aerr != nil {
			sheet_patch_plan_destroy(&pl, allocator)
			return false, aerr
		}
	}

	if workbook_edits_has_changes(wb_edits) {
		return true, nil
	}
	for &pl in plans {
		if len(pl.cell_edits) > 0 || len(pl.deleted_rows) > 0 || len(pl.appended_rows) > 0 {
			return true, nil
		}
	}
	return false, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
commit_ods :: proc(
	ov: ^edit.Overlay,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	sm_raw := &ov.base.ext.sheet
	sm_view, sm_ok := tape.sheet_map_view(sm_raw)
	if !sm_ok {
		return {}, edit.refuse(.Unsupported, SHEET_NO_ARCHIVE_MSG)
	}
	sm := &sm_view
	archive := sm_raw.archive
	if !ov.dirty {
		cp := slice.clone(archive, allocator) or_return
		return edit.Commit_Result{bytes = cp, allocator = allocator}, nil
	}
	edit.ensure_linked(ov) or_return

	str_pool := make([dynamic]string, allocator)
	defer {
		for s in str_pool { delete(s, allocator) }
		delete(str_pool)
	}
	plans := make([dynamic]Sheet_Patch_Plan, 0, len(sm.sheets), allocator)
	defer {
		for &pl in plans { sheet_patch_plan_destroy(&pl, allocator) }
		delete(plans)
	}
	wb_edits := Workbook_Edits{
		renames = make([dynamic]Sheet_Rename, allocator),
		deletes = make([dynamic]Sheet_Delete, allocator),
		adds    = make([dynamic]Sheet_Add, allocator),
	}
	defer workbook_edits_destroy(&wb_edits)

	any_changes := build_sheet_patch_plans(ov, sm, .Ods, opts, &plans, &wb_edits, &str_pool, allocator) or_return
	if !any_changes {
		cp := slice.clone(archive, allocator) or_return
		return edit.Commit_Result{bytes = cp, allocator = allocator}, nil
	}

	z, zerr := zip_open(archive, opts.budget, allocator)
	if zerr != nil {
		return {}, edit.refuse(.Invalid_Result, "cannot reopen source ODS archive")
	}
	defer zip_destroy(&z)

	content_entry, has_content := zip_find(&z, "content.xml")
	if !has_content {
		return {}, edit.refuse(.Invalid_Result, "ODS archive missing content.xml")
	}
	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)
	inflated := u64(0)
	content_bytes := extract_zip_part(&z, content_entry, &entry_buf, opts.budget, &inflated, "failed to extract ODS content.xml", allocator) or_return
	patched_content := ods_patch_content_xml(content_bytes, plans[:], allocator) or_return
	defer delete(patched_content, allocator)

	if workbook_edits_has_changes(&wb_edits) {
		wb_patched := ods_patch_workbook_tables(patched_content, ov, &wb_edits, .No_Header in sm.flags, sm.header_row, &str_pool, allocator) or_return
		delete(patched_content, allocator)
		patched_content = wb_patched
	}

	// Reassemble ZIP enforcing ODF 1.2 §3.3: `mimetype` first, STORE, zero extra field.
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, max(len(archive), 4096)); serr != nil {
		return {}, serr
	}
	zw: Zip_Writer
	zip_writer_init(&zw, &out, allocator)
	defer zip_writer_destroy(&zw)

	write_ok := false
	defer if !write_ok {
		ops_write.out_drop(&out)
	}

	if werr := zip_writer_add(&zw, "mimetype", transmute([]u8)string(ODS_MIMETYPE), false, orig = nil); werr != nil {
		if ae, is_ae := werr.(runtime.Allocator_Error); is_ae { return {}, ae }
		return {}, edit.refuse(.Invalid_Result, "failed to write ODS mimetype entry")
	}
	for &e in z.entries {
		if e.name == "mimetype" {
			continue
		}
		if e.name == "content.xml" {
			if werr := zip_writer_add(&zw, e.name, patched_content, e.method != ZIP_METHOD_STORE, orig = &e); werr != nil {
				if ae, is_ae := werr.(runtime.Allocator_Error); is_ae { return {}, ae }
				return {}, edit.refuse(.Invalid_Result, "failed to write patched ODS content.xml")
			}
		} else {
			if werr := zip_writer_copy_entry(&zw, &z, &e); werr != nil {
				if ae, is_ae := werr.(runtime.Allocator_Error); is_ae { return {}, ae }
				return {}, edit.refuse(.Invalid_Result, "failed to copy untouched ODS ZIP entry")
			}
		}
	}
	if ferr := zip_writer_finish(&zw, z.comment); ferr != nil {
		if ae, is_ae := ferr.(runtime.Allocator_Error); is_ae { return {}, ae }
		return {}, edit.refuse(.Invalid_Result, "failed to finalize patched ODS archive")
	}

	out_bytes, oerr := ops_write.out_finish(&out)
	if oerr != nil {
		if ae, is_ae := oerr.(runtime.Allocator_Error); is_ae { return {}, ae }
		return {}, edit.refuse(.Invalid_Result, "failed to finish ODS output buffer")
	}
	write_ok = true
	return edit.Commit_Result{bytes = out_bytes, allocator = allocator}, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
commit_xlsx :: proc(
	ov: ^edit.Overlay,
	opts: edit.Options,
	allocator: runtime.Allocator,
) -> (res: edit.Commit_Result, err: edit.Error) {
	sm_raw := &ov.base.ext.sheet
	sm_view, sm_ok := tape.sheet_map_view(sm_raw)
	if !sm_ok {
		return {}, edit.refuse(.Unsupported, SHEET_NO_ARCHIVE_MSG)
	}
	sm := &sm_view
	archive := sm_raw.archive
	// Clean overlay -> byte-identical verbatim copy of original archive.
	if !ov.dirty {
		cp := slice.clone(archive, allocator) or_return
		return edit.Commit_Result{bytes = cp, allocator = allocator}, nil
	}
	edit.ensure_linked(ov) or_return

	str_pool := make([dynamic]string, allocator)
	defer {
		for s in str_pool { delete(s, allocator) }
		delete(str_pool)
	}

	plans := make([dynamic]Sheet_Patch_Plan, 0, len(sm.sheets), allocator)
	defer {
		for &pl in plans { sheet_patch_plan_destroy(&pl, allocator) }
		delete(plans)
	}
	wb_edits := Workbook_Edits{
		renames = make([dynamic]Sheet_Rename, allocator),
		deletes = make([dynamic]Sheet_Delete, allocator),
		adds    = make([dynamic]Sheet_Add, allocator),
	}
	defer workbook_edits_destroy(&wb_edits)

	any_changes := build_sheet_patch_plans(ov, sm, .Xlsx, opts, &plans, &wb_edits, &str_pool, allocator) or_return
	if !any_changes {
		cp := slice.clone(archive, allocator) or_return
		return edit.Commit_Result{bytes = cp, allocator = allocator}, nil
	}

	// Open original ZIP archive.
	z, zerr := zip_open(archive, opts.budget, allocator)
	if zerr != nil {
		return {}, edit.refuse(.Invalid_Result, "cannot reopen source XLSX archive")
	}
	defer zip_destroy(&z)

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)
	inflated := u64(0)

	// Parse `xl/_rels/workbook.xml.rels` to locate sharedStrings, styles, calcChain, and pivotCaches.
	ss_target := ""
	defer delete(ss_target, allocator)
	styles_target := ""
	defer delete(styles_target, allocator)
	calc_chain_target := ""
	defer delete(calc_chain_target, allocator)
	pivot_targets := make([dynamic]string, allocator)
	defer {
		for pt in pivot_targets { delete(pt, allocator) }
		delete(pivot_targets)
	}

	rels_owned_buf := make([dynamic]u8, allocator)
	defer delete(rels_owned_buf)
	rels_bytes: []u8
	rels_entry, has_rels := zip_find(&z, "xl/_rels/workbook.xml.rels")
	if has_rels {
		rels_bytes = extract_zip_part(&z, rels_entry, &rels_owned_buf, opts.budget, &inflated, "failed to extract workbook.xml.rels", allocator) or_return
		rels := make([dynamic]Xlsx_Rel, allocator)
		defer {
			for r in rels {
				delete(r.id, allocator)
				delete(r.target, allocator)
			}
			delete(rels)
		}
		if _, perr := xlsx_parse_rels_xml(rels_bytes, &rels, 64, true, nil, 0, allocator); perr != nil {
			return {}, edit.refuse(.Invalid_Result, "malformed workbook.xml.rels")
		}
		for rel in rels {
			if rel.is_shared_strings && len(ss_target) == 0 {
				if res_t, ok_r := xlsx_resolve_target(rel.target, allocator); ok_r == nil {
					ss_target = res_t
				}
			} else if rel.is_styles && len(styles_target) == 0 {
				if res_t, ok_r := xlsx_resolve_target(rel.target, allocator); ok_r == nil {
					styles_target = res_t
				}
			} else if rel.is_calc_chain && len(calc_chain_target) == 0 {
				if res_t, ok_r := xlsx_resolve_target(rel.target, allocator); ok_r == nil {
					calc_chain_target = res_t
				}
			} else if rel.is_pivot_cache_def {
				if res_t, ok_r := xlsx_resolve_target(rel.target, allocator); ok_r == nil {
					if _, aerr := append(&pivot_targets, res_t); aerr != nil {
						delete(res_t, allocator)
						return {}, aerr
					}
				}
			}
		}
	}
	if len(calc_chain_target) == 0 {
		if _, has_cc := zip_find(&z, "xl/calcChain.xml"); has_cc {
			calc_chain_target = strings.clone("xl/calcChain.xml", allocator) or_return
		}
	}

	// Load optional styles (`xl/styles.xml`) for date-style checks (never mutated!).
	date_1904 := .Date_1904 in sm.flags
	styles := Xlsx_Styles{
		xf_kinds  = make([dynamic]Xlsx_Date_Kind, allocator),
		xf_styled = make([dynamic]bool, allocator),
		date_1904 = date_1904,
	}
	defer xlsx_styles_destroy(&styles)
	st_entry: ^Zip_Entry
	has_st: bool
	if len(styles_target) > 0 {
		st_entry, has_st = zip_find(&z, styles_target)
	}
	if !has_st {
		st_entry, has_st = zip_find(&z, "xl/styles.xml")
	}
	if has_st {
		st_bytes := extract_zip_part(&z, st_entry, &entry_buf, opts.budget, &inflated, "failed to extract styles.xml", allocator) or_return
		if _, sperr := xlsx_parse_styles_xml(st_bytes, &styles, 64, true, nil, 0, allocator); sperr != nil {
			if ae, is_ae := sperr.(runtime.Allocator_Error); is_ae { return {}, ae }
			if ex, is_ex := sperr.(tape.Exceeded); is_ex { return {}, ex }
			return {}, edit.refuse(.Invalid_Result, "malformed styles.xml")
		}
	}

	// Initialize append-only `sharedStrings.xml` patcher if present in input archive.
	ss_owned_buf := make([dynamic]u8, allocator)
	defer delete(ss_owned_buf)
	ss_patcher: Ss_Patcher
	defer ss_patcher_destroy(&ss_patcher)
	ss_entry_name := ""
	ss_entry: ^Zip_Entry
	has_ss: bool
	if len(ss_target) > 0 {
		ss_entry, has_ss = zip_find(&z, ss_target)
	}
	if !has_ss {
		ss_entry, has_ss = zip_find(&z, "xl/sharedStrings.xml")
	}
	if has_ss {
		ss_entry_name = ss_entry.name
		ss_bytes := extract_zip_part(&z, ss_entry, &ss_owned_buf, opts.budget, &inflated, "failed to extract sharedStrings.xml", allocator) or_return
		ss_patcher_init(&ss_patcher, ss_bytes, opts.budget, allocator) or_return
	}

	// Map of ZIP entry path -> patched bytes, plus lists of newly added parts, dropped parts, and content-type overrides.
	patched_parts := make(map[string][]u8, 8, allocator)
	defer {
		for _, pb in patched_parts { delete(pb, allocator) }
		delete(patched_parts)
	}
	added_parts := make([dynamic]Added_Zip_Part, allocator)
	defer {
		for ap in added_parts {
			delete(ap.name, allocator)
			delete(ap.data, allocator)
		}
		delete(added_parts)
	}
	dropped_parts := make([dynamic]string, allocator)
	defer delete(dropped_parts)
	added_overrides := make([dynamic]Added_Override, allocator)
	defer delete(added_overrides)

	// 1. Patch modified worksheets, comments/VML, and expanded Excel Tables.
	any_ws_changes := false
	for &pl in plans {
		if len(pl.cell_edits) == 0 && len(pl.deleted_rows) == 0 && len(pl.appended_rows) == 0 {
			continue
		}

		if pl.compact_deleted_rows {
			if unsafe_rel := xlsx_sheet_has_unsafe_compact_rels(&z, pl.target, &entry_buf, opts.budget, &inflated, allocator) or_return; unsafe_rel {
				return {}, edit.refuse(.Bad_Order, "mid-sheet row delete is unsupported on worksheets with tables, comments, drawings, hyperlinks, or pivot tables")
			}
		}

		comment_edits := make([dynamic]Cell_Patch, allocator)
		defer delete(comment_edits)
		sheet_ws_dirty := len(pl.deleted_rows) > 0 || len(pl.appended_rows) > 0
		for ce in pl.cell_edits {
			if ce.val_edited || ce.formula_kind == .Set {
				sheet_ws_dirty = true
			} else if ce.formula_kind == .Delete {
				if _, has_f := find_sheet_formula(pl.formulas, ce.row_num, ce.col); has_f {
					sheet_ws_dirty = true
				}
			}
			if ce.comment_kind != .Keep {
				append(&comment_edits, ce) or_return
			}
		}
		for ar in pl.appended_rows {
			for ac in ar.cells {
				if ac.comment_kind != .Keep {
					append(&comment_edits, ac) or_return
				}
			}
		}

		if pl.compact_deleted_rows && len(comment_edits) > 0 {
			return {}, edit.refuse(.Bad_Order, "mid-sheet row delete cannot be combined with comment edits")
		}
		if len(comment_edits) > 0 {
			patch_xlsx_sheet_comments(
				&z, pl.target, comment_edits[:], &patched_parts, &added_parts, &added_overrides,
				&str_pool, &entry_buf, opts.budget, &inflated, allocator,
			) or_return
		}

		if sheet_ws_dirty {
			any_ws_changes = true
			ws_entry, has_ws := zip_find(&z, pl.target)
			if !has_ws {
				return {}, edit.refuse(.Invalid_Result, "target worksheet entry missing from archive")
			}
			ws_bytes := extract_zip_part(&z, ws_entry, &entry_buf, opts.budget, &inflated, "failed to extract worksheet XML", allocator) or_return
			ws_patched := xlsx_patch_worksheet_xml(ws_bytes, &pl, &styles, &ss_patcher if has_ss else nil, date_1904, allocator) or_return
			if pl.compact_deleted_rows {
				compacted, cerr := xlsx_compact_rows_xml(ws_patched, pl.deleted_rows[:], allocator)
				delete(ws_patched, allocator)
				if cerr != nil {
					return {}, cerr
				}
				ws_patched = compacted
			}
			put_patched_part(&patched_parts, ws_entry.name, ws_patched, allocator) or_return

			if pl.table_new_rhi > 0 && len(pl.table_target) > 0 {
				if te, has_te := zip_find(&z, pl.table_target); has_te {
					tbytes := extract_zip_part(&z, te, &entry_buf, opts.budget, &inflated, "failed to extract table XML", allocator) or_return
					if t_patched, t_changed := xlsx_patch_table_xml(tbytes, pl.table_new_rhi, allocator) or_return; t_changed {
						put_patched_part(&patched_parts, te.name, t_patched, allocator) or_return
					}
				}
			}
		}
	}

	// 1b. Encode newly added worksheets (`--all-sheets`) and mark deleted worksheets for removal.
	wb_has_struct := workbook_edits_has_changes(&wb_edits)
	added_wb_rels := make([dynamic]Added_Rel, allocator)
	defer {
		for ar in added_wb_rels { delete(ar.out_id, allocator) }
		delete(added_wb_rels)
	}
	if wb_has_struct {
		any_ws_changes = true
		for d in wb_edits.deletes {
			if len(d.target) > 0 {
				append(&dropped_parts, d.target) or_return
				d_rels := xlsx_rels_path_for(d.target, allocator) or_return
				if d_rels_entry, has_dr := zip_find(&z, d_rels); has_dr {
					d_rels_pushed := false
					defer if !d_rels_pushed { delete(d_rels, allocator) }
					d_rels_bytes := extract_zip_part(&z, d_rels_entry, &entry_buf, opts.budget, &inflated, "failed to extract deleted worksheet rels", allocator) or_return
					dsrels := make([dynamic]Xlsx_Sheet_Rel, allocator)
					defer {
						for sr in dsrels {
							delete(sr.id, allocator)
							delete(sr.target, allocator)
						}
						delete(dsrels)
					}
					if _, perr := xlsx_parse_sheet_rels_xml(d_rels_bytes, xlsx_dir_of(d.target), &dsrels, 64, true, nil, 0, allocator); perr != nil {
						return {}, edit.refuse(.Invalid_Result, "malformed deleted worksheet rels")
					}
					for sr in dsrels {
						#partial switch sr.kind {
						case .Pivot_Table:
							return {}, edit.refuse(.Bad_Order, "cannot delete worksheet containing a pivot table")
						case .Table, .Comments, .Threaded_Comments, .Vml_Drawing:
							if len(sr.target) > 0 {
								tcp := strings.clone(sr.target, allocator) or_return
								if _, aerr := append(&str_pool, tcp); aerr != nil {
									delete(tcp, allocator)
									return {}, aerr
								}
								append(&dropped_parts, tcp) or_return
							}
						}
					}
					append(&str_pool, d_rels) or_return
					d_rels_pushed = true
					append(&dropped_parts, d_rels) or_return
				} else {
					delete(d_rels, allocator)
				}
			}
		}
		for ad in wb_edits.adds {
			spath := pick_unused_zip_part(&z, added_parts[:], "xl/worksheets/sheet", ".xml", allocator) or_return
			sheet_comments := make([dynamic]Xlsx_Write_Comment, allocator)
			defer delete(sheet_comments)
			sxml, serr := encode_overlay_xlsx_sheet(
				ov, ad.handle, .No_Header in sm.flags, sm.header_row, &styles, &ss_patcher if has_ss else nil,
				date_1904, &str_pool, &sheet_comments, allocator,
			)
			if serr != nil {
				delete(spath, allocator)
				return {}, serr
			}
			if _, aerr := append(&added_parts, Added_Zip_Part{name = spath, data = sxml}); aerr != nil {
				delete(spath, allocator)
				delete(sxml, allocator)
				return {}, aerr
			}

			ov_part := strings.concatenate({"/", spath}, allocator) or_return
			if _, aerr := append(&str_pool, ov_part); aerr != nil {
				delete(ov_part, allocator)
				return {}, aerr
			}
			append(&added_overrides, Added_Override{
				part_name    = ov_part,
				content_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml",
			}) or_return

			rel_tgt := spath[3:] if strings.has_prefix(spath, "xl/") else ov_part
			append(&added_wb_rels, Added_Rel{
				rel_type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet",
				target   = rel_tgt,
			}) or_return

			if len(sheet_comments) > 0 {
				cpath := pick_unused_zip_part(&z, added_parts[:], "xl/comments", ".xml", allocator) or_return
				cxml := make([dynamic]u8, 0, 512, allocator)
				if cerr := xlsx_encode_comments_xml(&cxml, sheet_comments[:]); cerr != nil {
					delete(cpath, allocator)
					delete(cxml)
					return {}, cerr
				}
				if _, aerr := append(&added_parts, Added_Zip_Part{name = cpath, data = cxml[:]}); aerr != nil {
					delete(cpath, allocator)
					delete(cxml)
					return {}, aerr
				}
				cov_part := strings.concatenate({"/", cpath}, allocator) or_return
				if _, aerr := append(&str_pool, cov_part); aerr != nil {
					delete(cov_part, allocator)
					return {}, aerr
				}
				append(&added_overrides, Added_Override{
					part_name    = cov_part,
					content_type = "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml",
				}) or_return

				rpath := xlsx_rels_path_for(spath, allocator) or_return
				rxml := make([dynamic]u8, 0, 256, allocator)
				crel_tgt := cpath[3:] if strings.has_prefix(cpath, "xl/") else cpath
				if rerr := append_str(&rxml,
					`<?xml version="1.0" encoding="UTF-8" standalone="yes"?>` +
					`<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">` +
					`<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments" Target="../`,
				); rerr != nil {
					delete(rpath, allocator)
					delete(rxml)
					return {}, rerr
				}
				if rerr := xml_append_attr_escaped(&rxml, crel_tgt); rerr != nil {
					delete(rpath, allocator)
					delete(rxml)
					return {}, rerr
				}
				if rerr := append_str(&rxml, `"/></Relationships>`); rerr != nil {
					delete(rpath, allocator)
					delete(rxml)
					return {}, rerr
				}
				if _, aerr := append(&added_parts, Added_Zip_Part{name = rpath, data = rxml[:]}); aerr != nil {
					delete(rpath, allocator)
					delete(rxml)
					return {}, aerr
				}
			}
		}
	}

	// 2. Patch `sharedStrings.xml` if any string cells were written.
	if has_ss {
		if ss_patched, ss_changed := ss_patcher_apply(&ss_patcher, allocator) or_return; ss_changed {
			put_patched_part(&patched_parts, ss_entry_name, ss_patched, allocator) or_return
		}
	}

	// 3. Cached-formula / pivot-cache invalidation + workbook metadata (`workbook.xml`, `workbook.xml.rels`, `[Content_Types].xml`).
	drop_calc_chain := any_ws_changes && len(calc_chain_target) > 0
	if drop_calc_chain {
		append(&dropped_parts, calc_chain_target) or_return
	}

	//    a) First add new worksheet relationships (and drop calcChain if needed) so we know each added sheet's `rId`.
	if has_rels && (drop_calc_chain || len(added_wb_rels) > 0) {
		if rp, rch := xlsx_patch_rels_multi_xml(rels_bytes, drop_calc_chain, nil, added_wb_rels[:], allocator) or_return; rch {
			put_patched_part(&patched_parts, rels_entry.name, rp, allocator) or_return
		}
	}

	//    b) `xl/workbook.xml`: apply worksheet rename/delete/add and `<calcPr fullCalcOnLoad="1"/>`.
	deleted_rids := make([dynamic]string, allocator)
	defer {
		for dr in deleted_rids { delete(dr, allocator) }
		delete(deleted_rids)
	}
	if any_ws_changes || wb_has_struct {
		if wb_entry, has_wb := zip_find(&z, "xl/workbook.xml"); has_wb {
			cur_wb := extract_zip_part(&z, wb_entry, &entry_buf, opts.budget, &inflated, "failed to extract workbook.xml", allocator) or_return
			if wb_has_struct {
				add_refs := make([]Xlsx_Added_Sheet_Ref, len(wb_edits.adds), allocator) or_return
				defer delete(add_refs, allocator)
				for ad, i in wb_edits.adds {
					add_refs[i] = {name = ad.name, rid = added_wb_rels[i].out_id}
				}
				if wbp, wbch := xlsx_patch_workbook_sheets_xml(cur_wb, wb_edits.renames[:], wb_edits.deletes[:], add_refs, &deleted_rids, allocator) or_return; wbch {
					put_patched_part(&patched_parts, wb_entry.name, wbp, allocator) or_return
					cur_wb = wbp
				}
			}
			if any_ws_changes {
				if wbp2, wbch2 := xlsx_patch_workbook_xml(cur_wb, true, allocator) or_return; wbch2 {
					put_patched_part(&patched_parts, wb_entry.name, wbp2, allocator) or_return
				}
			}
		}

		// Strip deleted worksheet relationships from `xl/_rels/workbook.xml.rels`.
		if has_rels && len(deleted_rids) > 0 {
			cur_rels := patched_parts[rels_entry.name] if rels_entry.name in patched_parts else rels_bytes
			if rp2, rch2 := xlsx_patch_rels_multi_xml(cur_rels, false, deleted_rids[:], nil, allocator) or_return; rch2 {
				put_patched_part(&patched_parts, rels_entry.name, rp2, allocator) or_return
			}
		}

		//    c) Pivot caches (`xl/pivotCache/pivotCacheDefinition*.xml`): `refreshOnLoad="1"`.
		for pt in pivot_targets {
			if pe, has_pe := zip_find(&z, pt); has_pe {
				pb := extract_zip_part(&z, pe, &entry_buf, opts.budget, &inflated, "failed to extract pivotCacheDefinition XML", allocator) or_return
				if pp, pch := xlsx_patch_pivot_cache_xml(pb, allocator) or_return; pch {
					put_patched_part(&patched_parts, pe.name, pp, allocator) or_return
				}
			}
		}
	}

	//    d) `[Content_Types].xml`: drop calcChain / deleted worksheets and add Overrides for new parts.
	if len(dropped_parts) > 0 || len(added_overrides) > 0 {
		if ct_entry, has_ct := zip_find(&z, "[Content_Types].xml"); has_ct {
			ctb := extract_zip_part(&z, ct_entry, &entry_buf, opts.budget, &inflated, "failed to extract [Content_Types].xml", allocator) or_return
			if ctp, ctch := xlsx_patch_content_types_multi_xml(ctb, dropped_parts[:], added_overrides[:], allocator) or_return; ctch {
				put_patched_part(&patched_parts, ct_entry.name, ctp, allocator) or_return
			}
		}
	}

	// 4. Reassemble ZIP archive preserving untouched entries raw-compressed byte-identically.
	out: ops_write.Out
	if serr := ops_write.out_start(&out, allocator, {}, max(len(archive), 4096)); serr != nil {
		return {}, serr
	}
	zw: Zip_Writer
	zip_writer_init(&zw, &out, allocator)
	defer zip_writer_destroy(&zw)

	write_ok := false
	defer if !write_ok {
		ops_write.out_drop(&out)
	}

	for &e in z.entries {
		is_dropped := false
		for dp in dropped_parts {
			if spell.ascii_eq_fold(e.name, dp) {
				is_dropped = true
				break
			}
		}
		if is_dropped {
			continue
		}
		if pbytes, is_patched := patched_parts[e.name]; is_patched {
			if werr := zip_writer_add(&zw, e.name, pbytes, e.method != ZIP_METHOD_STORE, orig = &e); werr != nil {
				if ae, is_ae := werr.(runtime.Allocator_Error); is_ae {
					return {}, ae
				}
				return {}, edit.refuse(.Invalid_Result, "failed to write patched ZIP entry")
			}
		} else {
			if werr := zip_writer_copy_entry(&zw, &z, &e); werr != nil {
				if ae, is_ae := werr.(runtime.Allocator_Error); is_ae {
					return {}, ae
				}
				return {}, edit.refuse(.Invalid_Result, "failed to copy untouched ZIP entry")
			}
		}
	}
	for ap in added_parts {
		if werr := zip_writer_add(&zw, ap.name, ap.data, true); werr != nil {
			if ae, is_ae := werr.(runtime.Allocator_Error); is_ae {
				return {}, ae
			}
			return {}, edit.refuse(.Invalid_Result, "failed to write new ZIP entry")
		}
	}
	if ferr := zip_writer_finish(&zw, z.comment); ferr != nil {
		if ae, is_ae := ferr.(runtime.Allocator_Error); is_ae {
			return {}, ae
		}
		return {}, edit.refuse(.Invalid_Result, "failed to finalize patched ZIP archive")
	}

	out_bytes, oerr := ops_write.out_finish(&out)
	if oerr != nil {
		if ae, is_ae := oerr.(runtime.Allocator_Error); is_ae {
			return {}, ae
		}
		return {}, edit.refuse(.Invalid_Result, "failed to finish output buffer")
	}
	write_ok = true
	return edit.Commit_Result{bytes = out_bytes, allocator = allocator}, nil
}
