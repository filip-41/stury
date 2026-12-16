package sheet

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"

// Lightweight streaming workbook inspection API (`inspect` / `workbook_info_destroy`)
// for Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) files.

Sheet_State :: enum u8 {
	Visible,
	Hidden,
	Very_Hidden,
}

Table_Info :: struct {
	name:             string,
	display_name:     string,
	ref:              string,
	header_row_count: int,
	totals_row_count: int,
	columns:          []string,
}

Defined_Name_Info :: struct {
	name:           string,
	value:          string,
	local_sheet_id: int, // -1 for workbook scope
}

// Field order is append-only for positional-literal compatibility: fields added after the
// original layout (`headers` was last) go at the end, never before `headers`.
Sheet_Info :: struct {
	name:                    string,
	index:                   int,
	state:                   Sheet_State,
	hidden:                  bool,
	row_count:               int,
	col_count:               int,
	headers:                 []string,
	hidden_row_count:        int,
	hidden_col_count:        int,
	has_formulas:            bool,
	missing_cached_formulas: int,
	error_cell_count:        int,
	merge_count:             int,
	comment_count:           int,
	data_validation_count:   int,
	has_auto_filter:         bool,
	auto_filter_ref:         string,
	tables:                  []Table_Info,
}

Workbook_Info :: struct {
	spec:              Spec,
	date_1904:         bool,
	sheets:            []Sheet_Info,
	allocator:         runtime.Allocator,
	has_macros:        bool,
	has_calc_chain:    bool,
	pivot_cache_count: int,
	full_calc_on_load: bool,
	defined_names:     []Defined_Name_Info,
}

@(private = "file")
MAX_HEADER_PREVIEW :: 128

@(private = "file", optimization_mode = "favor_size")
sheet_info_destroy :: proc(s: Sheet_Info, a: runtime.Allocator) {
	delete(s.name, a)
	for h in s.headers {
		delete(h, a)
	}
	delete(s.headers, a)
	delete(s.auto_filter_ref, a)
	for tbl in s.tables {
		delete(tbl.name, a)
		delete(tbl.display_name, a)
		delete(tbl.ref, a)
		for c in tbl.columns {
			delete(c, a)
		}
		delete(tbl.columns, a)
	}
	delete(s.tables, a)
}

// Frees all allocations owned by `info` and zeroes the struct.
@(optimization_mode = "favor_size")
workbook_info_destroy :: proc(info: ^Workbook_Info) {
	if info == nil {
		return
	}
	a := info.allocator
	for s in info.sheets {
		sheet_info_destroy(s, a)
	}
	delete(info.sheets, a)
	for dn in info.defined_names {
		delete(dn.name, a)
		delete(dn.value, a)
	}
	delete(info.defined_names, a)
	info^ = {}
}

// Inspects an `.xlsx` or `.ods` workbook without materializing a `tape.Document`.
// Inspects all sheets (ignoring per-read `opts.sheet` selectors); for `.xlsx`, `row_count`
// reports the 1-based max non-empty row index (accounting for sparse `<row r="...">` gaps
// while omitting trailing empty rows), and counts rows containing uncached formula cells
// (`has_formulas` / `missing_cached_formulas`).
@(require_results, optimization_mode = "favor_size")
inspect :: proc(
	src: []u8,
	spec: Spec,
	opts := Options{},
	allocator := context.allocator,
) -> (info: Workbook_Info, err: tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	info = Workbook_Info{
		spec      = spec,
		allocator = allocator,
	}
	defer if err != nil {
		workbook_info_destroy(&info)
	}

	switch spec {
	case .Xlsx:
		xlsx_inspect(src, opts, &info, allocator) or_return
	case .Ods:
		ods_inspect(src, opts, &info, allocator) or_return
	}
	return info, nil
}

@(private = "file", require_results)
sheet_charge_mem :: #force_inline proc "contextless" (used: ^u64, add: u64, limit: u64) -> tape.Error {
	if add > max(u64) - used^ || used^ + add > limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	used^ += add
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
sheet_clone_budgeted :: proc(s: string, meta_mem: ^u64, mem_limit: u64, a: runtime.Allocator) -> (out: string, err: tape.Error) {
	if len(s) == 0 { return "", nil }
	sheet_charge_mem(meta_mem, u64(len(s)), mem_limit) or_return
	cp, aerr := strings.clone(s, a)
	if aerr != nil { return "", aerr }
	return cp, nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
finalize_inspect_headers :: proc(
	si: ^Sheet_Info,
	row_max_col: int,
	hdr_vals: []string,
	hdr_set: []bool,
	meta_mem: ^u64,
	mem_limit: u64,
	allocator: runtime.Allocator,
	skip_hidden_cols: []u32 = nil,
) -> tape.Error {
	n_hdr := min(row_max_col, MAX_HEADER_PREVIEW)
	if n_hdr <= 0 {
		return nil
	}
	is_hidden_col :: proc "contextless" (cols: []u32, ci: int) -> bool {
		if len(cols) == 0 { return false }
		target := u32(ci)
		lo, hi := 0, len(cols)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			if cols[mid] < target {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		return lo < len(cols) && cols[lo] == target
	}
	vis_n := 0
	for ci in 0 ..< n_hdr {
		if !is_hidden_col(skip_hidden_cols, ci) {
			vis_n += 1
		}
	}
	if vis_n <= 0 {
		return nil
	}
	sheet_charge_mem(meta_mem, u64(vis_n) * size_of(string), mem_limit) or_return
	hdrs := make([]string, vis_n, allocator) or_return
	si.headers = hdrs
	col_buf: [8]u8
	out_i := 0
	for ci in 0 ..< n_hdr {
		if is_hidden_col(skip_hidden_cols, ci) {
			continue
		}
		if ci < len(hdr_set) && hdr_set[ci] {
			hdrs[out_i] = hdr_vals[ci]
			hdr_vals[ci] = ""
		} else {
			hdrs[out_i] = sheet_clone_budgeted(col_index_to_letters(ci, col_buf[:]), meta_mem, mem_limit, allocator) or_return
		}
		out_i += 1
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
xlsx_inspect :: proc(
	src: []u8,
	opts: Options,
	info: ^Workbook_Info,
	allocator: runtime.Allocator,
) -> tape.Error {
	wb_meta: Xlsx_Workbook_Meta
	xlsx_workbook_meta_init(&wb_meta, allocator)
	defer xlsx_workbook_meta_destroy(&wb_meta)

	ctx := xlsx_open_ctx(src, opts, allocator, &wb_meta, info) or_return
	defer xlsx_open_ctx_destroy(&ctx)

	mem_limit := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	meta_mem := u64(0)
	if len(wb_meta.defined_names) > 0 {
		sheet_charge_mem(&meta_mem, u64(len(wb_meta.defined_names)) * size_of(Defined_Name_Info), mem_limit) or_return
		dns := make([]Defined_Name_Info, len(wb_meta.defined_names), allocator) or_return
		info.defined_names = dns
		for dn, di in wb_meta.defined_names {
			dns[di] = {
				name           = sheet_clone_budgeted(dn.name, &meta_mem, mem_limit, allocator) or_return,
				value          = sheet_clone_budgeted(dn.value, &meta_mem, mem_limit, allocator) or_return,
				local_sheet_id = dn.local_sheet_id,
			}
		}
	}
	refs := ctx.refs[:]
	if len(refs) == 0 {
		return nil
	}
	sopts := sheet_opts_of(opts)
	sel_indices := make([dynamic]int, allocator)
	defer delete(sel_indices)
	if sopts.sheet != "" {
		names := make([]string, len(refs), allocator) or_return
		defer delete(names, allocator)
		for ref, i in refs { names[i] = ref.name }
		idx, ok := select_sheet_index(names, sopts.sheet)
		if !ok {
			return fault_at(0, .Sheet_Not_Found)
		}
		if (.Skip_Hidden_Sheets in sopts.flags) && refs[idx].state != .Visible {
			return fault_at(0, .Sheet_Not_Found)
		}
		append(&sel_indices, idx) or_return
	} else {
		for ref, i in refs {
			if (.Skip_Hidden_Sheets in sopts.flags) && ref.state != .Visible {
				continue
			}
			append(&sel_indices, i) or_return
		}
	}
	if len(sel_indices) == 0 {
		return nil
	}
	sheet_charge_mem(&meta_mem, u64(len(sel_indices)) * size_of(Sheet_Info), mem_limit) or_return
	sheets := make([]Sheet_Info, len(sel_indices), allocator) or_return
	info.sheets = sheets

	for orig_i, out_i in sel_indices {
		ref := refs[orig_i]
		ws_entry, has_ws := zip_find(&ctx.z, ref.target)
		if !has_ws {
			return fault_at(0, .Bad_Workbook)
		}
		ws_bytes := zip_extract(&ctx.z, ws_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return

		si := &sheets[out_i]
		si.name = sheet_clone_budgeted(ref.name, &meta_mem, mem_limit, allocator) or_return
		si.index = orig_i
		si.state = ref.state
		si.hidden = ref.state != .Visible

		xlsx_inspect_worksheet(ws_bytes, &ctx.ss, &ctx.styles, si, sopts, opts.budget, &meta_mem, mem_limit, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return

		// Inspect per-sheet linked parts (Excel Tables + legacy/threaded comments).
		srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
		defer xlsx_destroy_sheet_rels(&srels, allocator)
		if has_srels, _ := xlsx_load_sheet_rels(&ctx.z, ref.target, &ctx.entry_buf, &srels, opts.budget, &ctx.inflated_total, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return; has_srels {
			tbl_list := make([dynamic]Table_Info, allocator)
			defer {
				for tb in tbl_list {
					delete(tb.name, allocator)
					delete(tb.display_name, allocator)
					delete(tb.ref, allocator)
					for c in tb.columns { delete(c, allocator) }
					delete(tb.columns, allocator)
				}
				delete(tbl_list)
			}
			for sr in srels {
				#partial switch sr.kind {
				case .Table:
					te, has_te := zip_find(&ctx.z, sr.target)
					if !has_te { continue }
					tbytes := zip_extract(&ctx.z, te, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
					td, tok := xlsx_parse_table_xml(tbytes, sr.target, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
					if !tok { continue }
					defer xlsx_table_def_destroy(&td)
					sheet_charge_mem(&meta_mem, u64(len(td.columns)) * size_of(string), mem_limit) or_return
					cols := make([]string, len(td.columns), allocator) or_return
					ti := Table_Info{
						header_row_count = td.header_row_count,
						totals_row_count = td.totals_row_count,
						columns          = cols,
					}
					ti_kept := false
					defer if !ti_kept {
						delete(ti.name, allocator)
						delete(ti.display_name, allocator)
						delete(ti.ref, allocator)
						for c in ti.columns { delete(c, allocator) }
						delete(ti.columns, allocator)
					}
					ti.name = sheet_clone_budgeted(td.name, &meta_mem, mem_limit, allocator) or_return
					ti.display_name = sheet_clone_budgeted(td.display_name, &meta_mem, mem_limit, allocator) or_return
					ti.ref = sheet_clone_budgeted(td.ref, &meta_mem, mem_limit, allocator) or_return
					for col_s, ci in td.columns {
						cols[ci] = sheet_clone_budgeted(col_s, &meta_mem, mem_limit, allocator) or_return
					}
					append(&tbl_list, ti) or_return
					ti_kept = true
				case .Comments, .Threaded_Comments:
					items := make([dynamic]Xlsx_Comment_Item, allocator)
					defer {
						for it in items { delete(it.text, allocator) }
						delete(items)
					}
					if found_c, _ := xlsx_load_comments_part(&ctx.z, sr, &ctx.entry_buf, &items, opts.budget, &ctx.inflated_total, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return; found_c {
						si.comment_count += len(items)
					}
				}
			}
			if len(tbl_list) > 0 {
				sheet_charge_mem(&meta_mem, u64(len(tbl_list)) * size_of(Table_Info), mem_limit) or_return
				si.tables = make([]Table_Info, len(tbl_list), allocator) or_return
				copy(si.tables, tbl_list[:])
				clear(&tbl_list) // ownership moved into `si.tables`
			}
		}
	}
	return nil
}

@(private = "file", require_results, optimization_mode = "favor_size")
xlsx_inspect_worksheet :: proc(
	xml_bytes: []u8,
	ss: ^Shared_Strings,
	styles: ^Xlsx_Styles,
	si: ^Sheet_Info,
	sopts: Sheet_Options,
	budget: tape.Budget,
	meta_mem: ^u64,
	mem_limit: u64,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	v_buf := make([dynamic]u8, allocator)
	defer delete(v_buf)
	is_buf := make([dynamic]u8, allocator)
	defer delete(is_buf)
	cell_wb := Parsed_Workbook{strings = make([dynamic]u8, allocator)}
	defer delete(cell_wb.strings)

	hdr_vals := make([dynamic]string, allocator)
	hdr_set := make([dynamic]bool, allocator)
	defer {
		for s in hdr_vals { delete(s, allocator) }
		delete(hdr_vals)
		delete(hdr_set)
	}

	saw_worksheet := false
	in_sheet_data := false
	sheet_data_depth := 0
	in_row := false
	row_depth := 0
	in_cell := false
	cell_depth := 0
	in_v := false
	v_depth := 0
	is_st: Xlsx_Inline_Str

	saw_v := false
	saw_is := false
	saw_f := false
	v_raw := ""
	v_has_raw := false
	is_raw := ""
	is_has_raw := false

	next_row_num := u64(1)
	cur_row_num := u64(0)
	cur_row_has_r := false
	cur_hidden := false
	max_used_row := u64(0)
	row_max_col := 0
	captured_headers := false
	want_hdr_row := u64(sopts.header_row)
	skip_hidden_rows := .Skip_Hidden_Rows in sopts.flags
	skip_hidden_cols := .Skip_Hidden_Cols in sopts.flags
	cell_col := 0
	next_col := 0
	cell_type := Xlsx_Cell_Type.Number
	cell_style := -1
	hidden_cols_seen := make([dynamic]u32, allocator)
	defer delete(hidden_cols_seen)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_worksheet {
				return fault_at(0, .Bad_Workbook)
			}
			return nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !saw_worksheet {
				if xr.depth <= 1 {
					if loc != "worksheet" {
						return fault_at(0, .Bad_Workbook)
					}
					saw_worksheet = true
				}
				continue
			}
			if !in_sheet_data {
				if loc == "sheetData" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					base_sort.ordered(hidden_cols_seen[:])
					seen_n := 0
					for ci in 0 ..< len(hidden_cols_seen) {
						if seen_n == 0 || hidden_cols_seen[seen_n - 1] != hidden_cols_seen[ci] {
							hidden_cols_seen[seen_n] = hidden_cols_seen[ci]
							seen_n += 1
						}
					}
					si.hidden_col_count = seen_n
					if !tok.self_closing {
						in_sheet_data = true
						sheet_data_depth = xr.depth
						next_row_num = 1
					}
				} else if loc == "col" && xr.depth <= 3 {
					cmin, cmax, chidden, col_ok := xlsx_parse_col_range_attrs(xml_attrs(&xr), &scratch) or_return
					if col_ok && chidden {
						for cidx in (cmin - 1) ..< cmax {
							if len(hidden_cols_seen) >= MAX_SHEET_COLS {
								break
							}
							append(&hidden_cols_seen, u32(cidx)) or_return
						}
					}
				} else if loc == "mergeCell" {
					if si.merge_count < max(int) {
						si.merge_count += 1
					}
				} else if loc == "dataValidation" {
					if si.data_validation_count < max(int) {
						si.data_validation_count += 1
					}
				} else if loc == "autoFilter" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					si.has_auto_filter = true
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						if len(rv) > 0 && len(si.auto_filter_ref) == 0 {
							si.auto_filter_ref = sheet_clone_budgeted(rv, meta_mem, mem_limit, allocator) or_return
						}
					}
				}
				continue
			}
			if !in_row {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "row" && cur_depth == sheet_data_depth + 1 {
					row_num, row_has_r, row_hidden := xlsx_parse_row_attrs(xml_attrs(&xr), next_row_num, &scratch, saturate_overflow = true) or_return
					next_row_num = row_num + 1 if row_num < max(u64) else max(u64)
					if tok.self_closing {
						// A hidden blank row counts as hidden even though it extends no used row.
						if row_hidden && si.hidden_row_count < max(int) {
							si.hidden_row_count += 1
						}
					} else {
						in_row = true
						row_depth = xr.depth
						cur_row_num = row_num
						cur_row_has_r = row_has_r
						cur_hidden = row_hidden
						row_max_col = 0
						next_col = 0
						if !captured_headers {
							for s in hdr_vals { delete(s, allocator) }
							clear(&hdr_vals)
							clear(&hdr_set)
						}
					}
				}
				continue
			}
			if !in_cell {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "c" && cur_depth == row_depth + 1 {
					ca := xlsx_parse_cell_attrs(xml_attrs(&xr), next_col, &scratch) or_return
					if ca.has_r && !cur_row_has_r && ca.row > cur_row_num {
						cur_row_num = ca.row
						next_row_num = ca.row + 1 if ca.row < max(u64) else max(u64)
					}
					next_col = ca.col + 1
					cell_col = ca.col
					cell_type = ca.cell_type
					cell_style = ca.cell_style
					clear(&v_buf)
					clear(&is_buf)
					v_raw, v_has_raw = "", false
					is_raw, is_has_raw = "", false
					saw_v = false
					saw_is = false
					saw_f = false
					in_v = false
					is_st = {}
					if !tok.self_closing {
						in_cell = true
						cell_depth = xr.depth
					}
				}
				continue
			}

			cur_depth := xr.depth + (1 if tok.self_closing else 0)
			if cur_depth == cell_depth + 1 {
				if loc == "v" {
					saw_v = true
					if !tok.self_closing {
						in_v = true
						v_depth = xr.depth
					}
				} else if loc == "is" {
					saw_is = true
					if !tok.self_closing {
						is_st.in_is = true
						is_st.is_depth = xr.depth
					}
				} else if loc == "f" {
					saw_f = true
				}
			} else if is_st.in_is {
				xlsx_inline_str_start(&is_st, loc, tok.self_closing, xr.depth)
			}

		case .End_Elem:
			if in_cell {
				if in_v && xr.depth < v_depth {
					in_v = false
				}
				if is_st.in_is {
					xlsx_inline_str_end(&is_st, tok, xr.depth)
				}
				if xr.depth < cell_depth {
					in_cell = false
					in_v = false
					is_st = {}
					v_text := text_accum_str(v_raw, v_has_raw, v_buf[:])
					is_text := text_accum_str(is_raw, is_has_raw, is_buf[:])

					has_val := false
					switch cell_type {
					case .Number, .Shared, .Bool:
						has_val = saw_v && len(v_text) > 0
					case .Str, .Err, .Date:
						has_val = saw_v
					case .Inline_Str:
						has_val = saw_is
					}
					if saw_f {
						si.has_formulas = true
						if !has_val && si.missing_cached_formulas < max(int) {
							si.missing_cached_formulas += 1
						}
					}
					if cell_type == .Err && has_val && si.error_cell_count < max(int) {
						si.error_cell_count += 1
					}
					if has_val || saw_f {
						if cell_col >= MAX_SHEET_COLS {
							return tape.Exceeded{at = 0, kind = .Memory}
						}
						if cell_col + 1 > row_max_col {
							row_max_col = cell_col + 1
						}
						want_this_row := !captured_headers && ((want_hdr_row == 0 && (!cur_hidden || !skip_hidden_rows)) || (want_hdr_row > 0 && cur_row_num == want_hdr_row))
						if want_this_row && has_val && cell_col < MAX_HEADER_PREVIEW {
							clear(&cell_wb.strings)
							cell := xlsx_finish_cell(&cell_wb, ss, styles, cell_type, cell_style, v_text, is_text, saw_v, saw_is, budget) or_return
							if cell.kind != .Empty {
								hdr_buf: [64]u8
								htext := sheet_clone_budgeted(cell_header_text(&cell_wb, cell, cell_col, hdr_buf[:]), meta_mem, mem_limit, allocator) or_return
								if cell_col >= len(hdr_vals) {
									if rerr := resize(&hdr_vals, cell_col + 1); rerr != nil {
										delete(htext, allocator)
										return rerr
									}
									if rerr := resize(&hdr_set, cell_col + 1); rerr != nil {
										delete(htext, allocator)
										return rerr
									}
								}
								delete(hdr_vals[cell_col], allocator)
								hdr_vals[cell_col] = htext
								hdr_set[cell_col] = true
							}
						}
					}
				}
			} else if in_row && xr.depth < row_depth {
				in_row = false
				if row_max_col > 0 {
					if cur_hidden && si.hidden_row_count < max(int) {
						si.hidden_row_count += 1
					}
					if cur_row_num > u64(MAX_SHEET_ROWS) {
						return tape.Exceeded{at = 0, kind = .Nodes}
					}
					if cur_row_num > max_used_row {
						max_used_row = cur_row_num
					}
					si.row_count = int(max_used_row)
					if row_max_col > si.col_count {
						si.col_count = row_max_col
					}
					want_this_row := !captured_headers && ((want_hdr_row == 0 && (!cur_hidden || !skip_hidden_rows)) || (want_hdr_row > 0 && cur_row_num == want_hdr_row))
					if want_this_row {
						captured_headers = true
						hcols := hidden_cols_seen[:si.hidden_col_count] if skip_hidden_cols else nil
						finalize_inspect_headers(si, row_max_col, hdr_vals[:], hdr_set[:], meta_mem, mem_limit, allocator, hcols) or_return
					}
				} else if cur_hidden && si.hidden_row_count < max(int) {
					// Hidden rows with no cells count as hidden (without extending used rows).
					si.hidden_row_count += 1
				}
			} else if in_sheet_data && xr.depth < sheet_data_depth {
				in_sheet_data = false
			}

		case .Text:
			if in_cell {
				if in_v {
					text_accum_push(&v_raw, &v_has_raw, &v_buf, tok, mem_limit) or_return
				} else if is_st.in_is && is_st.in_t && is_st.is_phonetic == 0 {
					text_accum_push(&is_raw, &is_has_raw, &is_buf, tok, mem_limit) or_return
				}
			}
		}
	}
}

@(private = "file", require_results, optimization_mode = "favor_size")
ods_inspect :: proc(
	src: []u8,
	opts: Options,
	info: ^Workbook_Info,
	allocator: runtime.Allocator,
) -> tape.Error {
	max_depth := tape.read_depth(opts)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	steps := u64(0)
	step_limit := opts.budget.steps

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)
	styles_buf := make([dynamic]u8, allocator)
	defer delete(styles_buf)
	styles_bytes, content_bytes := ods_extract_archive_xml(src, opts.budget, &styles_buf, &entry_buf, &steps, allocator) or_return

	return ods_inspect_content_xml(content_bytes, styles_bytes, info, sheet_opts_of(opts), opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator)
}

@(private = "file")
Ods_Inspect_Row :: struct {
	col_cursor:       u64,
	max_col:          int,
	has_formula:      bool,
	hidden:           bool,
	missing_formulas: u64,
	merges:           u64,
	comments:         u64,
	errors:           u64,
	captured_headers: bool,
	hdr_vals:         ^[dynamic]string,
	hdr_set:          ^[dynamic]bool,
	cell_wb:          ^Parsed_Workbook,
	budget:           tape.Budget,
	meta_mem:         ^u64,
	mem_limit:        u64,
}

@(private = "file", optimization_mode = "favor_size")
ods_is_error_text :: proc "contextless" (s: string) -> bool {
	if len(s) >= 4 && s[0] == 'E' && s[1] == 'r' && s[2] == 'r' && s[3] == ':' {
		return true
	}
	if len(s) >= 2 && s[0] == '#' {
		switch s {
		case "#DIV/0!", "#REF!", "#NAME?", "#VALUE!", "#N/A", "#NUM!", "#NULL!":
			return true
		}
	}
	return false
}

@(private = "file", require_results, optimization_mode = "favor_size")
finish_ods_inspect_cell :: proc(
	row: ^Ods_Inspect_Row,
	is_cov: bool,
	has_formula: bool,
	vtype: Ods_Value_Type,
	val_attr: string,
	has_val_attr: bool,
	text_val: string,
	has_p: bool,
	cell_rep: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	start_col := row.col_cursor
	if cell_rep <= u64(MAX_SHEET_COLS) + 1 && start_col <= u64(MAX_SHEET_COLS) + 1 - cell_rep {
		row.col_cursor = start_col + cell_rep
	} else {
		row.col_cursor = u64(MAX_SHEET_COLS) + 1
	}
	if is_cov {
		return nil
	}
	clear(&row.cell_wb.strings)
	cell := ods_finish_cell(row.cell_wb, vtype, val_attr, has_val_attr, text_val, has_p, row.budget) or_return
	has_val := cell.kind != .Empty
	if !has_val && !has_formula {
		return nil
	}
	if start_col >= u64(MAX_SHEET_COLS) || row.col_cursor > u64(MAX_SHEET_COLS) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	end_col := int(row.col_cursor)
	if has_formula {
		row.has_formula = true
		if !has_val && u64(end_col) > start_col {
			row.missing_formulas += u64(end_col) - start_col
		} else if cell.kind == .String && ods_is_error_text(wb_str(row.cell_wb, cell.val.str.lo, cell.val.str.n)) && u64(end_col) > start_col {
			row.errors += u64(end_col) - start_col
		}
	}
	if end_col > row.max_col {
		row.max_col = end_col
	}
	if !row.captured_headers && has_val && start_col < u64(MAX_HEADER_PREVIEW) {
		fill_end := int(min(row.col_cursor, u64(MAX_HEADER_PREVIEW)))
		if fill_end > len(row.hdr_vals^) {
			resize(row.hdr_vals, fill_end) or_return
			resize(row.hdr_set, fill_end) or_return
		}
		hdr_buf: [64]u8
		cell_text := cell_header_text(row.cell_wb, cell, int(start_col), hdr_buf[:])
		for ci in int(start_col) ..< fill_end {
			cl := sheet_clone_budgeted(cell_text, row.meta_mem, row.mem_limit, allocator) or_return
			delete(row.hdr_vals[ci], allocator)
			row.hdr_vals[ci] = cl
			row.hdr_set[ci] = true
		}
	}
	return nil
}

@(private = "file")
ods_saturate_add_int :: #force_inline proc "contextless" (dst: ^int, add: u64) {
	a := min(add, u64(max(int)))
	if a > u64(max(int)) - u64(dst^) {
		dst^ = max(int)
	} else {
		dst^ += int(a)
	}
}

@(private = "file", require_results, optimization_mode = "favor_size")
ods_inspect_content_xml :: proc(
	xml_bytes: []u8,
	styles_bytes: []u8,
	info: ^Workbook_Info,
	sopts: Sheet_Options,
	budget: tape.Budget,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	cell_text := Ods_Cell_Text{buf = make([dynamic]u8, allocator)}
	defer delete(cell_text.buf)
	val_attr_buf := make([dynamic]u8, allocator)
	defer delete(val_attr_buf)

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	meta_mem := u64(0)
	text_expanded := u64(0)

	styles: Ods_Style_State
	ods_style_init(&styles, true, false, allocator, &meta_mem, mem_limit)
	defer ods_style_destroy(&styles)
	if len(styles_bytes) > 0 {
		_ = ods_style_parse_xml(&styles, styles_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	}

	sheets_dyn := make([dynamic]Sheet_Info, allocator)
	defer if len(sheets_dyn) > 0 {
		for s in sheets_dyn { sheet_info_destroy(s, allocator) }
		delete(sheets_dyn)
	}
	dnames_dyn := make([dynamic]Defined_Name_Info, allocator)
	defer if len(dnames_dyn) > 0 {
		for dn in dnames_dyn {
			delete(dn.name, allocator)
			delete(dn.value, allocator)
		}
		delete(dnames_dyn)
	}

	hdr_vals := make([dynamic]string, allocator)
	hdr_set := make([dynamic]bool, allocator)
	defer {
		for s in hdr_vals { delete(s, allocator) }
		delete(hdr_vals)
		delete(hdr_set)
	}
	cell_wb := Parsed_Workbook{strings = make([dynamic]u8, allocator)}
	defer delete(cell_wb.strings)

	saw_spreadsheet := false
	in_spreadsheet := false
	ss_depth := 0

	in_table := false
	table_depth := 0
	nested_table_depth := 0
	cur_sheet_idx := -1
	pending_empty_rows := u64(0)
	ods_row_num := u64(1)
	ods_col_cursor := u64(0)
	ods_hidden_cols := make([dynamic]u32, allocator)
	defer delete(ods_hidden_cols)
	want_hdr_row := u64(sopts.header_row)
	skip_hidden_rows := .Skip_Hidden_Rows in sopts.flags
	skip_hidden_cols := .Skip_Hidden_Cols in sopts.flags

	row_st := Ods_Inspect_Row{
		hdr_vals  = &hdr_vals,
		hdr_set   = &hdr_set,
		cell_wb   = &cell_wb,
		budget    = budget,
		meta_mem  = &meta_mem,
		mem_limit = mem_limit,
	}

	in_row := false
	row_depth := 0
	row_rep := u64(1)

	in_cell := false
	cell_is_covered := false
	cell_depth := 0
	cell_rep := u64(1)
	cell_vtype := Ods_Value_Type.None
	cell_has_formula := false
	val_attr_raw := ""
	has_val_attr := false
	in_annot := false
	annot_depth := 0

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_spreadsheet {
				return fault_at(0, .Bad_Workbook)
			}
			// Apply `--sheet` / `--skip-hidden-sheets` selection if requested.
			if sopts.sheet != "" || (.Skip_Hidden_Sheets in sopts.flags) {
				if sopts.sheet != "" {
					names := make([]string, len(sheets_dyn), allocator) or_return
					defer delete(names, allocator)
					for sh, i in sheets_dyn { names[i] = sh.name }
					idx, ok := select_sheet_index(names, sopts.sheet)
					if !ok || ((.Skip_Hidden_Sheets in sopts.flags) && sheets_dyn[idx].hidden) {
						return fault_at(0, .Sheet_Not_Found)
					}
					keep := sheets_dyn[idx]
					for sh, i in sheets_dyn {
						if i == idx { continue }
						sheet_info_destroy(sh, allocator)
					}
					clear(&sheets_dyn)
					append(&sheets_dyn, keep) or_return
				} else {
					w := 0
					for i in 0 ..< len(sheets_dyn) {
						if sheets_dyn[i].hidden {
							sheet_info_destroy(sheets_dyn[i], allocator)
							continue
						}
						if w != i { sheets_dyn[w] = sheets_dyn[i] }
						w += 1
					}
					resize(&sheets_dyn, w) or_return
				}
			}
			shrink(&sheets_dyn)
			info.sheets = sheets_dyn[:]
			sheets_dyn = {}
			if len(dnames_dyn) > 0 {
				shrink(&dnames_dyn)
				info.defined_names = dnames_dyn[:]
				dnames_dyn = {}
			}
			return nil
		}

		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)

			// Capture hidden table/row/column styles inside `<office:automatic-styles>` / `<office:styles>`.
			if !in_spreadsheet {
				if loc == "spreadsheet" {
					saw_spreadsheet = true
					if !tok.self_closing {
						in_spreadsheet = true
						ss_depth = xr.depth
					}
				} else {
					ods_style_start(&styles, &xr, tok, loc, &scratch) or_return
				}
				continue
			}

			if !in_table {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "null-date" {
					if dv_a, has_dv := ods_find_attr(xml_attrs(&xr), "table:date-value", "date-value"); has_dv {
						dv := xml_attr_value(dv_a, &scratch) or_return
						if dv == "1904-01-01" {
							info.date_1904 = true
						}
					}
				} else if loc == "named-range" || loc == "named-expression" {
					attrs := xml_attrs(&xr)
					nm_a, has_nm := ods_find_attr(attrs, "table:name", "name")
					val_a, has_val := ods_find_attr(attrs, "table:cell-range-address", "cell-range-address")
					if !has_val {
						val_a, has_val = ods_find_attr(attrs, "table:expression", "expression")
					}
					if has_nm && has_val {
						nm_s := xml_attr_value(nm_a, &scratch) or_return
						nm_cp := sheet_clone_budgeted(nm_s, &meta_mem, mem_limit, allocator) or_return
						val_s, verr := xml_attr_value(val_a, &scratch)
						if verr != nil {
							delete(nm_cp, allocator)
							return verr
						}
						val_cp, vcerr := sheet_clone_budgeted(val_s, &meta_mem, mem_limit, allocator)
						if vcerr != nil {
							delete(nm_cp, allocator)
							return vcerr
						}
						sheet_charge_mem(&meta_mem, size_of(Defined_Name_Info), mem_limit) or_return
						if _, aerr := append(&dnames_dyn, Defined_Name_Info{name = nm_cp, value = val_cp, local_sheet_id = -1}); aerr != nil {
							delete(nm_cp, allocator)
							delete(val_cp, allocator)
							return aerr
						}
					}
				} else if loc == "database-range" {
					attrs := xml_attrs(&xr)
					if df_a, has_df := ods_find_attr(attrs, "table:display-filter-buttons", "display-filter-buttons"); has_df {
						df_s := xml_attr_value(df_a, &scratch) or_return
						if df_s == "true" || df_s == "1" {
							if tr_a, has_tr := ods_find_attr(attrs, "table:target-range-address", "target-range-address"); has_tr {
								tr_s := xml_attr_value(tr_a, &scratch) or_return
								sh_buf := make([dynamic]u8, allocator)
								defer delete(sh_buf)
								sh_part := ods_range_sheet_name(tr_s, &sh_buf)
								for &sh in sheets_dyn {
									if sh.name == sh_part && !sh.has_auto_filter {
										sh.has_auto_filter = true
										sh.auto_filter_ref = sheet_clone_budgeted(tr_s, &meta_mem, mem_limit, allocator) or_return
										break
									}
								}
							}
						}
					}
				} else if loc == "table" && cur_depth == ss_depth + 1 {
					nm, is_hidden := ods_parse_table_attrs(xml_attrs(&xr), &styles.hidden_sheets, &scratch) or_return
					sheet_charge_mem(&meta_mem, size_of(Sheet_Info), mem_limit) or_return
					nm_cp := sheet_clone_budgeted(nm, &meta_mem, mem_limit, allocator) or_return
					sh := Sheet_Info{
						name   = nm_cp,
						index  = len(sheets_dyn),
						state  = .Hidden if is_hidden else .Visible,
						hidden = is_hidden,
					}
					if _, aerr := append(&sheets_dyn, sh); aerr != nil {
						delete(nm_cp, allocator)
						return aerr
					}
					cur_sheet_idx = len(sheets_dyn) - 1
					pending_empty_rows = 0
					ods_row_num = 1
					ods_col_cursor = 0
					clear(&ods_hidden_cols)
					row_st.captured_headers = false
					if !tok.self_closing {
						in_table = true
						table_depth = xr.depth
						nested_table_depth = 0
					}
				}
				continue
			}

			// Ignore any nested `<table:table>` sub-tables inside cells/annotations.
			if loc == "table" {
				if !tok.self_closing {
					nested_table_depth += 1
				}
				continue
			}
			if nested_table_depth > 0 {
				continue
			}

			if !in_row {
				if loc == "table-column" {
					crep, chidden := ods_parse_col_attrs(xml_attrs(&xr), &styles.hidden_cols, &scratch) or_return
					if chidden && cur_sheet_idx >= 0 {
						si2 := &sheets_dyn[cur_sheet_idx]
						add := min(crep, u64(MAX_SHEET_COLS))
						if u64(si2.hidden_col_count) + add > u64(MAX_SHEET_COLS) {
							si2.hidden_col_count = MAX_SHEET_COLS
						} else {
							si2.hidden_col_count += int(add)
						}
						if skip_hidden_cols && ods_col_cursor < u64(MAX_HEADER_PREVIEW) {
							end_c := min(ods_col_cursor + add, u64(MAX_HEADER_PREVIEW))
							for ci := ods_col_cursor; ci < end_c; ci += 1 {
								append(&ods_hidden_cols, u32(ci)) or_return
							}
						}
					}
					if ods_col_cursor <= u64(MAX_SHEET_COLS) {
						ods_col_cursor += min(crep, u64(MAX_SHEET_COLS) - ods_col_cursor + 1)
					}
					continue
				}
				if loc == "table-row" {
					rep, rhidden := ods_parse_row_attrs(xml_attrs(&xr), &styles.hidden_rows, &scratch) or_return
					if tok.self_closing {
						if rhidden && cur_sheet_idx >= 0 {
							// Hidden blank rows count as hidden regardless of cell content.
							ods_saturate_add_int(&sheets_dyn[cur_sheet_idx].hidden_row_count, rep)
						}
						if sheets_dyn[cur_sheet_idx].row_count > 0 {
							ods_saturate_add_empty_rows(&pending_empty_rows, rep)
						}
						if ods_row_num <= u64(MAX_SHEET_ROWS) {
							ods_row_num += min(rep, u64(MAX_SHEET_ROWS) - ods_row_num + 1)
						}
					} else {
						in_row = true
						row_depth = xr.depth
						row_rep = rep
						row_st.hidden = rhidden
						row_st.col_cursor = 0
						row_st.max_col = 0
						row_st.has_formula = false
						row_st.missing_formulas = 0
						row_st.merges = 0
						row_st.comments = 0
						row_st.errors = 0
						if !row_st.captured_headers {
							for s in hdr_vals { delete(s, allocator) }
							clear(&hdr_vals)
							clear(&hdr_set)
						}
					}
				}
				continue
			}

			if !in_cell {
				is_cov := loc == "covered-table-cell"
				if loc == "table-cell" || is_cov {
					ca := ods_read_cell_attrs(xml_attrs(&xr), is_cov, &scratch, &val_attr_buf) or_return
					if !is_cov && (ca.col_span > 1 || ca.row_span > 1) {
						row_st.merges += 1
					}
					if tok.self_closing {
						finish_ods_inspect_cell(
							&row_st,
							is_cov,
							ca.has_formula,
							ca.vtype,
							ca.val_attr_raw,
							ca.has_val_attr,
							"",
							false,
							ca.rep,
							allocator,
						) or_return
					} else {
						in_cell = true
						cell_is_covered = is_cov
						cell_depth = xr.depth
						cell_rep = ca.rep
						cell_vtype = ca.vtype
						cell_has_formula = ca.has_formula
						val_attr_raw = ca.val_attr_raw
						has_val_attr = ca.has_val_attr
						in_annot = false
						ods_cell_text_reset(&cell_text)
					}
				}
				continue
			}

			if !in_annot && loc == "annotation" && (xr.depth + (1 if tok.self_closing else 0)) == cell_depth + 1 {
				row_st.comments += 1
				if !tok.self_closing {
					in_annot = true
					annot_depth = xr.depth
				}
				continue
			}

			if !in_annot && !cell_is_covered && !has_val_attr {
				ods_cell_text_start(&cell_text, &xr, tok, loc, cell_depth, &scratch, &text_expanded, mem_limit, budget) or_return
			}

		case .End_Elem:
			ods_style_end(&styles, xr.depth) or_return
			if nested_table_depth > 0 {
				if xml_tok_local(tok) == "table" {
					nested_table_depth -= 1
				}
				continue
			}
			if in_annot && xr.depth < annot_depth {
				in_annot = false
				continue
			}
			if cell_text.in_p && xr.depth < cell_text.p_depth {
				cell_text.in_p = false
			}
			if in_cell && xr.depth < cell_depth {
				in_cell = false
				finish_ods_inspect_cell(
					&row_st,
					cell_is_covered,
					cell_has_formula,
					cell_vtype,
					val_attr_raw,
					has_val_attr,
					ods_cell_text_str(&cell_text),
					cell_text.p_count > 0,
					cell_rep,
					allocator,
				) or_return
			}
			if in_row && xr.depth < row_depth {
				in_row = false
				si := &sheets_dyn[cur_sheet_idx]
				if row_st.max_col == 0 {
					if row_st.hidden {
						// Hidden rows with no cells count as hidden (without extending used rows).
						ods_saturate_add_int(&si.hidden_row_count, row_rep)
					}
					if si.row_count > 0 {
						ods_saturate_add_empty_rows(&pending_empty_rows, row_rep)
					}
				} else {
					if pending_empty_rows > u64(MAX_SHEET_ROWS) || row_rep > u64(MAX_SHEET_ROWS) {
						return tape.Exceeded{at = 0, kind = .Nodes}
					}
					total_add := pending_empty_rows + row_rep
					if total_add > u64(MAX_SHEET_ROWS) || u64(si.row_count) + total_add > u64(MAX_SHEET_ROWS) {
						return tape.Exceeded{at = 0, kind = .Nodes}
					}
					si.row_count += int(total_add)
					if row_st.hidden {
						ods_saturate_add_int(&si.hidden_row_count, row_rep)
					}
					pending_empty_rows = 0
					if row_st.max_col > si.col_count {
						si.col_count = row_st.max_col
					}
					if row_st.has_formula {
						si.has_formulas = true
						if row_st.missing_formulas > 0 {
							ods_saturate_add_int(&si.missing_cached_formulas, row_st.missing_formulas * row_rep)
						}
						if row_st.errors > 0 {
							ods_saturate_add_int(&si.error_cell_count, row_st.errors * row_rep)
						}
					}
					if row_st.merges > 0 {
						ods_saturate_add_int(&si.merge_count, row_st.merges * row_rep)
					}
					if row_st.comments > 0 {
						ods_saturate_add_int(&si.comment_count, row_st.comments * row_rep)
					}
					want_this_row := !row_st.captured_headers && ((want_hdr_row == 0 && (!row_st.hidden || !skip_hidden_rows)) || (want_hdr_row > 0 && want_hdr_row >= ods_row_num && want_hdr_row < ods_row_num + row_rep))
					if want_this_row {
						row_st.captured_headers = true
						hcols := ods_hidden_cols[:] if skip_hidden_cols else nil
						finalize_inspect_headers(si, row_st.max_col, hdr_vals[:], hdr_set[:], &meta_mem, mem_limit, allocator, hcols) or_return
					}
				}
				if ods_row_num <= u64(MAX_SHEET_ROWS) {
					ods_row_num += min(row_rep, u64(MAX_SHEET_ROWS) - ods_row_num + 1)
				}
			}
			if in_table && xr.depth < table_depth {
				in_table = false
				pending_empty_rows = 0
			}
			if in_spreadsheet && xr.depth < ss_depth {
				in_spreadsheet = false
			}

		case .Text:
			if nested_table_depth == 0 && !in_annot && in_cell && cell_text.in_p && !cell_is_covered && !has_val_attr {
				text_accum_push(&cell_text.raw, &cell_text.has_raw, &cell_text.buf, tok, mem_limit) or_return
			}
		}
	}
}
