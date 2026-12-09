package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Lightweight streaming workbook inspection API (`inspect` / `workbook_info_destroy`)
// for Excel (`.xlsx`) and OpenDocument Spreadsheet (`.ods`) files.

Sheet_State :: enum u8 {
	Visible,
	Hidden,
	Very_Hidden,
}

Sheet_Info :: struct {
	name:                    string,
	index:                   int,
	state:                   Sheet_State,
	hidden:                  bool,
	row_count:               int,
	col_count:               int,
	headers:                 []string,
	has_formulas:            bool,
	missing_cached_formulas: int,
}

Workbook_Info :: struct {
	spec:      Spec,
	date_1904: bool,
	sheets:    []Sheet_Info,
	allocator: runtime.Allocator,
}

@(private = "file")
MAX_HEADER_PREVIEW :: 128

// Frees all allocations owned by `info` and zeroes the struct.
workbook_info_destroy :: proc(info: ^Workbook_Info) {
	if info == nil {
		return
	}
	a := info.allocator
	for s in info.sheets {
		delete(s.name, a)
		for h in s.headers {
			delete(h, a)
		}
		delete(s.headers, a)
	}
	delete(info.sheets, a)
	info^ = {}
}

// Inspects an `.xlsx` or `.ods` workbook without materializing a `tape.Document`.
// Inspects all sheets (ignoring per-read `opts.sheet` selectors); for `.xlsx`, `row_count`
// reports the 1-based max non-empty row index (accounting for sparse `<row r="...">` gaps
// while omitting trailing empty rows), and counts rows containing uncached formula cells
// (`has_formulas` / `missing_cached_formulas`).
@(require_results)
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

@(private = "file", require_results)
sheet_clone_budgeted :: proc(s: string, meta_mem: ^u64, mem_limit: u64, a: runtime.Allocator) -> (out: string, err: tape.Error) {
	if len(s) == 0 { return "", nil }
	sheet_charge_mem(meta_mem, u64(len(s)), mem_limit) or_return
	cp, aerr := strings.clone(s, a)
	if aerr != nil { return "", aerr }
	return cp, nil
}

@(private = "file", require_results)
finalize_inspect_headers :: proc(
	si: ^Sheet_Info,
	row_max_col: int,
	hdr_vals: []string,
	hdr_set: []bool,
	meta_mem: ^u64,
	mem_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	n_hdr := min(row_max_col, MAX_HEADER_PREVIEW)
	if n_hdr <= 0 {
		return nil
	}
	sheet_charge_mem(meta_mem, u64(n_hdr) * size_of(string), mem_limit) or_return
	hdrs := make([]string, n_hdr, allocator) or_return
	si.headers = hdrs
	col_buf: [8]u8
	for ci in 0 ..< n_hdr {
		if ci < len(hdr_set) && hdr_set[ci] {
			hdrs[ci] = hdr_vals[ci]
			hdr_vals[ci] = ""
		} else {
			hdrs[ci] = sheet_clone_budgeted(col_index_to_letters(ci, col_buf[:]), meta_mem, mem_limit, allocator) or_return
		}
	}
	return nil
}

@(private = "file", require_results)
xlsx_inspect :: proc(
	src: []u8,
	opts: Options,
	info: ^Workbook_Info,
	allocator: runtime.Allocator,
) -> tape.Error {
	max_depth := tape.read_depth(opts)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	steps := u64(0)
	step_limit := opts.budget.steps
	inflated_total := u64(0)

	z := zip_open(src, opts.budget, allocator, &steps) or_return
	defer zip_destroy(&z)

	ct_entry, has_ct := zip_find(&z, "[Content_Types].xml")
	if !has_ct {
		return fault_at(0, .Bad_Workbook)
	}
	wb_entry, has_wb := zip_find(&z, "xl/workbook.xml")
	if !has_wb {
		return fault_at(0, .Bad_Workbook)
	}
	rels_entry, has_rels := zip_find(&z, "xl/_rels/workbook.xml.rels")
	if !has_rels {
		return fault_at(0, .Bad_Workbook)
	}

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)

	ct_bytes := zip_extract(&z, ct_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
	_ = xml_validate_well_formed(ct_bytes, max_depth, lax_utf8, &steps, step_limit, allocator) or_return

	wb_bytes := zip_extract(&z, wb_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
	refs := make([dynamic]Xlsx_Sheet_Ref, allocator)
	defer {
		for r in refs {
			delete(r.name, allocator)
			delete(r.rel_id, allocator)
			delete(r.target, allocator)
		}
		delete(refs)
	}
	date_1904 := false
	_ = xlsx_parse_workbook_xml(wb_bytes, &refs, &date_1904, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	info.date_1904 = date_1904

	rels_bytes := zip_extract(&z, rels_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
	rels := make([dynamic]Xlsx_Rel, allocator)
	defer {
		for r in rels {
			delete(r.id, allocator)
			delete(r.target, allocator)
		}
		delete(rels)
	}
	_ = xlsx_parse_rels_xml(rels_bytes, &rels, max_depth, lax_utf8, &steps, step_limit, allocator) or_return

	ss_target := ""
	defer delete(ss_target, allocator)
	styles_target := ""
	defer delete(styles_target, allocator)
	for rel in rels {
		if rel.is_shared_strings && len(ss_target) == 0 {
			if resolved, rerr := xlsx_resolve_target(rel.target, allocator); rerr == nil {
				ss_target = resolved
			} else if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
				return ae
			}
		}
		if rel.is_styles && len(styles_target) == 0 {
			if resolved, rerr := xlsx_resolve_target(rel.target, allocator); rerr == nil {
				styles_target = resolved
			} else if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
				return ae
			}
		}
	}

	for &ref in refs {
		found := false
		for rel in rels {
			if rel.id == ref.rel_id {
				ref.target = xlsx_resolve_target(rel.target, allocator) or_return
				found = true
				break
			}
		}
		if !found {
			return fault_at(0, .Bad_Workbook)
		}
	}

	ss := Shared_Strings{
		bytes     = make([dynamic]u8, allocator),
		spans     = make([dynamic]Str_Span, allocator),
		allocator = allocator,
	}
	defer shared_strings_destroy(&ss)
	ss_entry: ^Zip_Entry
	has_ss: bool
	if len(ss_target) > 0 {
		ss_entry, has_ss = zip_find(&z, ss_target)
	}
	if !has_ss {
		ss_entry, has_ss = zip_find(&z, "xl/sharedStrings.xml")
	}
	if has_ss {
		ss_bytes := zip_extract(&z, ss_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		_ = xlsx_parse_shared_strings(ss_bytes, &ss, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
		ss.present = true
	}

	styles := Xlsx_Styles{
		xf_kinds  = make([dynamic]Xlsx_Date_Kind, allocator),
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
		st_bytes := zip_extract(&z, st_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		_ = xlsx_parse_styles_xml(st_bytes, &styles, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	}

	if len(refs) == 0 {
		return nil
	}
	mem_limit := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	meta_mem := u64(0)
	sheet_charge_mem(&meta_mem, u64(len(refs)) * size_of(Sheet_Info), mem_limit) or_return
	sheets := make([]Sheet_Info, len(refs), allocator) or_return
	info.sheets = sheets

	for ref, i in refs {
		ws_entry, has_ws := zip_find(&z, ref.target)
		if !has_ws {
			return fault_at(0, .Bad_Workbook)
		}
		ws_bytes := zip_extract(&z, ws_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return

		si := &sheets[i]
		si.name = sheet_clone_budgeted(ref.name, &meta_mem, mem_limit, allocator) or_return
		si.index = i
		si.state = ref.state
		si.hidden = ref.state != .Visible

		xlsx_inspect_worksheet(ws_bytes, &ss, &styles, si, &meta_mem, mem_limit, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	}
	return nil
}

@(private = "file", require_results)
xlsx_format_header_cell :: proc(
	ss: ^Shared_Strings,
	styles: ^Xlsx_Styles,
	cell_type: Xlsx_Cell_Type,
	cell_style: int,
	v_text: string,
	is_text: string,
	saw_v: bool,
	saw_is: bool,
	meta_mem: ^u64,
	mem_limit: u64,
	a: runtime.Allocator,
) -> (text: string, non_empty: bool, err: tape.Error) {
	switch cell_type {
	case .Number:
		if !saw_v || len(v_text) == 0 {
			return "", false, nil
		}
		c, ok := parse_sheet_number(v_text)
		if !ok {
			return "", false, fault_at(0, .Bad_Cell)
		}
		if styles != nil && cell_style >= 0 && cell_style < len(styles.xf_kinds) {
			dk := styles.xf_kinds[cell_style]
			if dk != .None {
				serial := f64(c.val.i) if c.kind == .Int else c.val.f
				dbuf: [64]u8
				if iso, dok := xlsx_format_serial_date(serial, dk, styles.date_1904, &dbuf); dok {
					cl := sheet_clone_budgeted(iso, meta_mem, mem_limit, a) or_return
					return cl, true, nil
				}
			}
		}
		tmp: [48]u8
		if c.kind == .Int {
			k := spell.put_i64(raw_data(tmp[:]), c.val.i)
			cl := sheet_clone_budgeted(string(tmp[:k]), meta_mem, mem_limit, a) or_return
			return cl, true, nil
		}
		if fs, fok := spell.float64_text(c.val.f, tmp[:]); fok {
			cl := sheet_clone_budgeted(fs, meta_mem, mem_limit, a) or_return
			return cl, true, nil
		}
		cl := sheet_clone_budgeted(v_text, meta_mem, mem_limit, a) or_return
		return cl, true, nil

	case .Shared:
		if !saw_v || len(v_text) == 0 {
			return "", false, nil
		}
		if !ss.present {
			return "", false, fault_at(0, .Bad_Shared_String)
		}
		idx_u64, ok := parse_uint_range(v_text, 0, u64(max(int)))
		if !ok || int(idx_u64) >= len(ss.spans) {
			return "", false, fault_at(0, .Bad_Shared_String)
		}
		sp := ss.spans[int(idx_u64)]
		cl := sheet_clone_budgeted(string(ss.bytes[sp.lo:][:sp.n]), meta_mem, mem_limit, a) or_return
		return cl, true, nil

	case .Inline_Str:
		if !saw_is {
			return "", false, nil
		}
		cl := sheet_clone_budgeted(is_text, meta_mem, mem_limit, a) or_return
		return cl, true, nil

	case .Str, .Err, .Date:
		if !saw_v {
			return "", false, nil
		}
		cl := sheet_clone_budgeted(v_text, meta_mem, mem_limit, a) or_return
		return cl, true, nil

	case .Bool:
		if !saw_v || len(v_text) == 0 {
			return "", false, nil
		}
		if v_text == "1" || v_text == "true" || v_text == "TRUE" {
			cl := sheet_clone_budgeted("true", meta_mem, mem_limit, a) or_return
			return cl, true, nil
		}
		if v_text == "0" || v_text == "false" || v_text == "FALSE" {
			cl := sheet_clone_budgeted("false", meta_mem, mem_limit, a) or_return
			return cl, true, nil
		}
		return "", false, fault_at(0, .Bad_Cell)
	}
	return "", false, fault_at(0, .Bad_Cell)
}

@(private = "file", require_results)
xlsx_inspect_worksheet :: proc(
	xml_bytes: []u8,
	ss: ^Shared_Strings,
	styles: ^Xlsx_Styles,
	si: ^Sheet_Info,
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
	in_is := false
	is_depth := 0
	in_is_r := false
	is_r_depth := 0
	in_is_t := false
	is_t_depth := 0
	is_phonetic := 0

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
	max_used_row := u64(0)
	row_max_col := 0
	captured_headers := false
	cell_col := 0
	next_col := 0
	cell_type := Xlsx_Cell_Type.Number
	cell_style := -1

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
				if loc == "sheetData" && !tok.self_closing && xr.depth == 2 {
					in_sheet_data = true
					sheet_data_depth = xr.depth
					next_row_num = 1
				}
				continue
			}
			if !in_row {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "row" && cur_depth == sheet_data_depth + 1 {
					row_num := next_row_num
					row_has_r := false
					for a in xml_attrs(&xr) {
						if a.name == "r" {
							rs := xml_attr_value(a, &scratch) or_return
							if rv, rok := parse_uint_range(rs, 1, max(u64)); rok {
								row_num = rv
								row_has_r = true
							} else if len(rs) > 0 {
								all_digits, any_nz := true, false
								for ch in rs {
									if ch < '0' || ch > '9' {
										all_digits = false
										break
									}
									if ch != '0' { any_nz = true }
								}
								if all_digits && any_nz {
									row_num = max(u64)
									row_has_r = true
								}
							}
						}
					}
					next_row_num = row_num + 1 if row_num < max(u64) else max(u64)
					if !tok.self_closing {
						in_row = true
						row_depth = xr.depth
						cur_row_num = row_num
						cur_row_has_r = row_has_r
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
					col := next_col
					ctype := Xlsx_Cell_Type.Number
					cstyle := -1
					has_r := false
					for a in xml_attrs(&xr) {
						if a.name == "r" {
							rs := xml_attr_value(a, &scratch) or_return
							parsed_col, parsed_row, rok := parse_cell_ref(rs)
							if !rok {
								return fault_at(0, .Bad_Cell)
							}
							col = parsed_col
							if !cur_row_has_r && parsed_row > cur_row_num {
								cur_row_num = parsed_row
								next_row_num = parsed_row + 1 if parsed_row < max(u64) else max(u64)
							}
							has_r = true
						} else if a.name == "t" {
							ts := xml_attr_value(a, &scratch) or_return
							parsed_t, tok_ok := xlsx_parse_cell_type(ts)
							if !tok_ok {
								return fault_at(0, .Bad_Cell)
							}
							ctype = parsed_t
						} else if a.name == "s" {
							ss_val := xml_attr_value(a, &scratch) or_return
							if sv, sok := parse_uint_range(ss_val, 0, u64(max(int))); sok {
								cstyle = int(sv)
							}
						}
					}
					if !has_r && col >= MAX_SHEET_COLS {
						return tape.Exceeded{at = 0, kind = .Memory}
					}
					next_col = col + 1
					cell_col = col
					cell_type = ctype
					cell_style = cstyle
					clear(&v_buf)
					clear(&is_buf)
					v_raw, v_has_raw = "", false
					is_raw, is_has_raw = "", false
					saw_v = false
					saw_is = false
					saw_f = false
					in_v = false
					in_is = false
					in_is_r = false
					in_is_t = false
					is_phonetic = 0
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
						in_is = true
						is_depth = xr.depth
					}
				} else if loc == "f" {
					saw_f = true
				}
			} else if in_is {
				if loc == "rPh" && !tok.self_closing {
					is_phonetic += 1
				} else if is_phonetic == 0 {
					if !in_is_r && loc == "r" && !tok.self_closing && xr.depth == is_depth + 1 {
						in_is_r = true
						is_r_depth = xr.depth
					} else if !in_is_t && loc == "t" && !tok.self_closing {
						valid_parent := (in_is_r && xr.depth == is_r_depth + 1) || (!in_is_r && xr.depth == is_depth + 1)
						if valid_parent {
							in_is_t = true
							is_t_depth = xr.depth
						}
					}
				}
			}

		case .End_Elem:
			if in_cell {
				if in_v && xr.depth < v_depth {
					in_v = false
				}
				if in_is {
					if in_is_t && xr.depth < is_t_depth { in_is_t = false }
					if in_is_r && xr.depth < is_r_depth { in_is_r = false }
					if is_phonetic > 0 && xml_tok_local(tok) == "rPh" { is_phonetic -= 1 }
					if xr.depth < is_depth {
						in_is = false
						in_is_r = false
						in_is_t = false
						is_phonetic = 0
					}
				}
				if xr.depth < cell_depth {
					in_cell = false
					in_v = false
					in_is = false
					in_is_r = false
					in_is_t = false
					is_phonetic = 0
					v_text := v_raw if v_has_raw else string(v_buf[:])
					is_text := is_raw if is_has_raw else string(is_buf[:])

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
					if has_val || saw_f {
						if cell_col >= MAX_SHEET_COLS {
							return tape.Exceeded{at = 0, kind = .Memory}
						}
						if cell_col + 1 > row_max_col {
							row_max_col = cell_col + 1
						}
						if !captured_headers && has_val && cell_col < MAX_HEADER_PREVIEW {
							htext, non_empty := xlsx_format_header_cell(ss, styles, cell_type, cell_style, v_text, is_text, saw_v, saw_is, meta_mem, mem_limit, allocator) or_return
							if non_empty {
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
					if !captured_headers {
						captured_headers = true
						finalize_inspect_headers(si, row_max_col, hdr_vals[:], hdr_set[:], meta_mem, mem_limit, allocator) or_return
					}
				}
			} else if in_sheet_data && xr.depth < sheet_data_depth {
				in_sheet_data = false
			}

		case .Text:
			if in_cell {
				if in_v {
					text_accum_push(&v_raw, &v_has_raw, &v_buf, tok, mem_limit) or_return
				} else if in_is && in_is_t && is_phonetic == 0 {
					text_accum_push(&is_raw, &is_has_raw, &is_buf, tok, mem_limit) or_return
				}
			}
		}
	}
}

@(private = "file", require_results)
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
	inflated_total := u64(0)

	z := zip_open(src, opts.budget, allocator, &steps) or_return
	defer zip_destroy(&z)

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)

	if mt_entry, has_mt := zip_find(&z, "mimetype"); has_mt {
		mt_bytes := zip_extract(&z, mt_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		if string(mt_bytes) != ODS_MIMETYPE {
			return fault_at(u64(mt_entry.local_offset), .Bad_Mimetype)
		}
	}

	content_entry, has_content := zip_find(&z, "content.xml")
	if !has_content {
		return fault_at(0, .Bad_Workbook)
	}
	content_bytes := zip_extract(&z, content_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return

	return ods_inspect_content_xml(content_bytes, info, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator)
}

@(private = "file")
Ods_Inspect_Row :: struct {
	col_cursor:       u64,
	max_col:          int,
	has_formula:      bool,
	missing_formulas: u64,
	captured_headers: bool,
	hdr_vals:         ^[dynamic]string,
	hdr_set:          ^[dynamic]bool,
	meta_mem:         ^u64,
	mem_limit:        u64,
}

@(private = "file", require_results)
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
	has_val := false
	cell_text := ""
	switch vtype {
	case .None, .Void:
		if has_p && len(text_val) > 0 {
			has_val = true
			cell_text = text_val
		}
	case .Float, .Currency, .Percentage, .Boolean:
		raw := val_attr if has_val_attr else text_val
		if len(raw) > 0 {
			has_val = true
			cell_text = raw
		}
	case .Date, .Time:
		raw := val_attr if has_val_attr else text_val
		if len(raw) > 0 || has_val_attr || has_p {
			has_val = true
			cell_text = raw
		}
	case .String:
		raw := val_attr if has_val_attr else text_val
		if has_val_attr || has_p {
			has_val = true
			cell_text = raw
		}
	}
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
		for ci in int(start_col) ..< fill_end {
			cl := sheet_clone_budgeted(cell_text, row.meta_mem, row.mem_limit, allocator) or_return
			delete(row.hdr_vals[ci], allocator)
			row.hdr_vals[ci] = cl
			row.hdr_set[ci] = true
		}
	}
	return nil
}

@(private = "file", require_results)
ods_append_text_byte :: proc(
	text_raw: ^string,
	text_has_raw: ^bool,
	text_buf: ^[dynamic]u8,
	b: u8,
	mem_limit: u64,
) -> tape.Error {
	cur_len := u64(len(text_raw^)) if text_has_raw^ else u64(len(text_buf))
	if cur_len >= mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if text_has_raw^ {
		append(text_buf, ..transmute([]u8)text_raw^) or_return
		text_raw^, text_has_raw^ = "", false
	}
	append(text_buf, b) or_return
	return nil
}

@(private = "file", require_results)
ods_inspect_content_xml :: proc(
	xml_bytes: []u8,
	info: ^Workbook_Info,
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
	text_buf := make([dynamic]u8, allocator)
	defer delete(text_buf)
	val_attr_buf := make([dynamic]u8, allocator)
	defer delete(val_attr_buf)

	hidden_styles := make(map[string]struct{}, 8, allocator)
	defer {
		for k in hidden_styles { delete(k, allocator) }
		delete(hidden_styles)
	}

	sheets_dyn := make([dynamic]Sheet_Info, allocator)
	defer if len(sheets_dyn) > 0 {
		for s in sheets_dyn {
			delete(s.name, allocator)
			for h in s.headers { delete(h, allocator) }
			delete(s.headers, allocator)
		}
		delete(sheets_dyn)
	}

	hdr_vals := make([dynamic]string, allocator)
	hdr_set := make([dynamic]bool, allocator)
	defer {
		for s in hdr_vals { delete(s, allocator) }
		delete(hdr_vals)
		delete(hdr_set)
	}

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	meta_mem := u64(0)
	text_expanded := u64(0)

	in_table_style := false
	style_depth := 0
	cur_style_name := ""
	defer delete(cur_style_name, allocator)

	saw_spreadsheet := false
	in_spreadsheet := false
	ss_depth := 0

	in_table := false
	table_depth := 0
	nested_table_depth := 0
	cur_sheet_idx := -1
	pending_empty_rows := u64(0)

	row_st := Ods_Inspect_Row{
		hdr_vals  = &hdr_vals,
		hdr_set   = &hdr_set,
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
	text_raw := ""
	text_has_raw := false
	p_count := 0
	in_p := false
	p_depth := 0

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_spreadsheet {
				return fault_at(0, .Bad_Workbook)
			}
			shrink(&sheets_dyn)
			info.sheets = sheets_dyn[:]
			sheets_dyn = {}
			return nil
		}

		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)

			// Capture hidden table styles inside `<office:automatic-styles>` / `<office:styles>`.
			if !in_spreadsheet {
				if !in_table_style && loc == "style" && !tok.self_closing {
					attrs := xml_attrs(&xr)
					if fam_a, has_fam := ods_find_attr(attrs, "style:family", "family"); has_fam {
						fam := xml_attr_value(fam_a, &scratch) or_return
						if fam == "table" {
							if nm_a, has_nm := ods_find_attr(attrs, "style:name", "name"); has_nm {
								nm := xml_attr_value(nm_a, &scratch) or_return
								delete(cur_style_name, allocator)
								cur_style_name = strings.clone(nm, allocator) or_return
								in_table_style = true
								style_depth = xr.depth
							}
						}
					}
				} else if in_table_style && loc == "table-properties" {
					if disp_a, has_disp := ods_find_attr(xml_attrs(&xr), "table:display", "display"); has_disp {
						dv := xml_attr_value(disp_a, &scratch) or_return
						if (dv == "false" || dv == "0") && len(cur_style_name) > 0 && !(cur_style_name in hidden_styles) {
							sheet_charge_mem(&meta_mem, u64(len(cur_style_name)) + size_of(string), mem_limit) or_return
							reserve(&hidden_styles, len(hidden_styles) + 1) or_return
							k := strings.clone(cur_style_name, allocator) or_return
							hidden_styles[k] = {}
						}
					}
				} else if loc == "spreadsheet" {
					saw_spreadsheet = true
					if !tok.self_closing {
						in_spreadsheet = true
						ss_depth = xr.depth
					}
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
				} else if loc == "table" && cur_depth == ss_depth + 1 {
					attrs := xml_attrs(&xr)
					nm := ""
					if a, ok := ods_find_attr(attrs, "table:name", "name"); ok {
						nm = xml_attr_value(a, &scratch) or_return
					}
					is_hidden := false
					if sa, ok := ods_find_attr(attrs, "table:style-name", "style-name"); ok {
						sn := xml_attr_value(sa, &scratch) or_return
						if sn in hidden_styles {
							is_hidden = true
						}
					}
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
				if loc == "table-row" {
					rep := u64(1)
					if a, ok := ods_find_attr(xml_attrs(&xr), "table:number-rows-repeated", "number-rows-repeated"); ok {
						rs := xml_attr_value(a, &scratch) or_return
						r_u64, rok := parse_uint_range(rs, 1, max(u64))
						if !rok {
							return fault_at(0, .Bad_Attribute)
						}
						rep = r_u64
					}
					if tok.self_closing {
						if sheets_dyn[cur_sheet_idx].row_count > 0 {
							ods_saturate_add_empty_rows(&pending_empty_rows, rep)
						}
					} else {
						in_row = true
						row_depth = xr.depth
						row_rep = rep
						row_st.col_cursor = 0
						row_st.max_col = 0
						row_st.has_formula = false
						row_st.missing_formulas = 0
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
					attrs := xml_attrs(&xr)
					ca := ods_read_cell_attrs(attrs, is_cov, &scratch, &val_attr_buf) or_return
					has_f := false
					if !is_cov {
						_, has_f = ods_find_attr(attrs, "table:formula", "formula")
					}
					if tok.self_closing {
						finish_ods_inspect_cell(
							&row_st,
							is_cov,
							has_f,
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
						cell_has_formula = has_f
						val_attr_raw = ca.val_attr_raw
						has_val_attr = ca.has_val_attr
						clear(&text_buf)
						text_raw, text_has_raw = "", false
						p_count = 0
						in_p = false
					}
				}
				continue
			}

			if !cell_is_covered && !has_val_attr {
				if !in_p {
					cur_depth := xr.depth + (1 if tok.self_closing else 0)
					if cur_depth == cell_depth + 1 && (loc == "p" || loc == "h") {
						if p_count > 0 {
							ods_append_text_byte(&text_raw, &text_has_raw, &text_buf, '\n', mem_limit) or_return
						}
						p_count += 1
						if !tok.self_closing {
							in_p = true
							p_depth = xr.depth
						}
					}
				} else if loc == "s" {
					ods_append_space_run(xml_attrs(&xr), &text_raw, &text_has_raw, &text_buf, &scratch, &text_expanded, mem_limit, budget) or_return
				} else if loc == "tab" || loc == "line-break" {
					ods_append_text_byte(&text_raw, &text_has_raw, &text_buf, '\t' if loc == "tab" else '\n', mem_limit) or_return
				}
			}

		case .End_Elem:
			if in_table_style && xr.depth < style_depth {
				in_table_style = false
			}
			if nested_table_depth > 0 {
				if xml_tok_local(tok) == "table" {
					nested_table_depth -= 1
				}
				continue
			}
			if in_p && xr.depth < p_depth {
				in_p = false
			}
			if in_cell && xr.depth < cell_depth {
				in_cell = false
				text_val := text_raw if text_has_raw else string(text_buf[:])
				finish_ods_inspect_cell(
					&row_st,
					cell_is_covered,
					cell_has_formula,
					cell_vtype,
					val_attr_raw,
					has_val_attr,
					text_val,
					p_count > 0,
					cell_rep,
					allocator,
				) or_return
			}
			if in_row && xr.depth < row_depth {
				in_row = false
				si := &sheets_dyn[cur_sheet_idx]
				if row_st.max_col == 0 {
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
					pending_empty_rows = 0
					if row_st.max_col > si.col_count {
						si.col_count = row_st.max_col
					}
					if row_st.has_formula {
						si.has_formulas = true
						if row_st.missing_formulas > 0 {
							prod := row_st.missing_formulas * row_rep
							cur := u64(si.missing_cached_formulas)
							max_i := u64(max(int))
							if prod > max_i - cur {
								si.missing_cached_formulas = max(int)
							} else {
								si.missing_cached_formulas = int(cur + prod)
							}
						}
					}
					if !row_st.captured_headers {
						row_st.captured_headers = true
						finalize_inspect_headers(si, row_st.max_col, hdr_vals[:], hdr_set[:], &meta_mem, mem_limit, allocator) or_return
					}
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
			if nested_table_depth == 0 && in_cell && in_p && !cell_is_covered && !has_val_attr {
				text_accum_push(&text_raw, &text_has_raw, &text_buf, tok, mem_limit) or_return
			}
		}
	}
}
