package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) container & metadata parser:
// validates `[Content_Types].xml`, resolves `xl/workbook.xml` + `xl/_rels/workbook.xml.rels`,
// loads optional `sharedStrings.xml`, and dispatches selected worksheets to `xlsx_parse_worksheet`.

@(private)
Xlsx_Sheet_Ref :: struct {
	name:   string,
	rel_id: string,
	target: string,
	state:  Sheet_State,
}

@(private)
Xlsx_Rel :: struct {
	id:                 string,
	target:             string,
	is_shared_strings:  bool,
	is_styles:          bool,
	is_calc_chain:      bool,
	is_vba_project:     bool,
	is_pivot_cache_def: bool,
}

@(private)
Str_Span :: struct {
	lo: u32,
	n:  u32,
}

@(private)
Shared_Strings :: struct {
	bytes:     [dynamic]u8,
	spans:     [dynamic]Str_Span,
	present:   bool,
	allocator: runtime.Allocator,
}

@(private)
shared_strings_destroy :: proc(ss: ^Shared_Strings) {
	if ss == nil {
		return
	}
	delete(ss.bytes)
	delete(ss.spans)
	ss^ = {}
}

@(private, require_results)
xlsx_parse :: proc(
	src: []u8,
	opts: Options,
	wb: ^Parsed_Workbook,
	allocator: runtime.Allocator,
) -> tape.Error {
	sopts := sheet_opts_of(opts)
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

	// 1. Validate `[Content_Types].xml`.
	ct_bytes := zip_extract(&z, ct_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
	ct_tol := xml_validate_well_formed(ct_bytes, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	if ct_tol { wb.tolerated = true }

	// 2. Parse `xl/workbook.xml` for sheet list in document order.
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
	wb_meta: Xlsx_Workbook_Meta
	xlsx_workbook_meta_init(&wb_meta, allocator)
	defer xlsx_workbook_meta_destroy(&wb_meta)
	date_1904 := false
	wb_tol := xlsx_parse_workbook_xml(wb_bytes, &refs, &date_1904, max_depth, lax_utf8, &steps, step_limit, allocator, &wb_meta if sopts.selector == .Defined_Name else nil) or_return
	if wb_tol { wb.tolerated = true }
	wb.date_1904 = date_1904

	// 3. Parse `xl/_rels/workbook.xml.rels` and resolve sheet + sharedStrings + styles target paths.
	rels_bytes := zip_extract(&z, rels_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
	rels := make([dynamic]Xlsx_Rel, allocator)
	defer {
		for r in rels {
			delete(r.id, allocator)
			delete(r.target, allocator)
		}
		delete(rels)
	}
	rels_tol := xlsx_parse_rels_xml(rels_bytes, &rels, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	if rels_tol { wb.tolerated = true }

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

	// 4. Determine which sheets (and optional Table/Range/Defined_Name bounds) to read.
	Selected_Target :: struct {
		sheet_idx:         int,
		col_offset:        u32,
		col_limit:         u32,
		row_lo:            u32,
		row_hi:            u32,
		table_target:      string,
		table_header_rows: int,
		table_totals_rows: int,
	}
	selected := make([dynamic]Selected_Target, allocator)
	defer {
		for st in selected {
			delete(st.table_target, allocator)
		}
		delete(selected)
	}
	skip_hidden_sheets := .Skip_Hidden_Sheets in sopts.flags
	if sopts.all_sheets {
		for i in 0 ..< len(refs) {
			if skip_hidden_sheets && refs[i].state != .Visible {
				continue
			}
			append(&selected, Selected_Target{sheet_idx = i}) or_return
		}
	} else {
		if len(refs) == 0 {
			return fault_at(0, .Sheet_Not_Found)
		}
		names, nerr := make([]string, len(refs), allocator)
		if nerr != nil { return nerr }
		defer delete(names, allocator)
		for ref, i in refs {
			names[i] = ref.name
		}

		switch sopts.selector {
		case .Sheet:
			idx, ok := select_sheet_index(names, sopts.sheet)
			if sopts.sheet == "" && skip_hidden_sheets {
				// An empty selector means "first sheet" — under a skip filter that is the first
				// *visible* sheet, not sheet 0 (an explicit hidden selection below still refuses).
				idx, ok = -1, false
				for ref, i in refs {
					if ref.state == .Visible {
						idx, ok = i, true
						break
					}
				}
			}
			if !ok || (skip_hidden_sheets && refs[idx].state != .Visible) {
				return fault_at(0, .Sheet_Not_Found)
			}
			append(&selected, Selected_Target{sheet_idx = idx}) or_return

		case .Table:
			if len(sopts.sheet) == 0 {
				return tape.Bad_Option{"sheet"}
			}
			found_tbl := false
			for ref, si in refs {
				if skip_hidden_sheets && ref.state != .Visible {
					continue
				}
				rels_path := xlsx_rels_path_for(ref.target, allocator) or_return
				defer delete(rels_path, allocator)
				srels_entry, has_srels := zip_find(&z, rels_path)
				if !has_srels {
					continue
				}
				srels_bytes := zip_extract(&z, srels_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
				srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
				defer {
					for sr in srels {
						delete(sr.id, allocator)
						delete(sr.target, allocator)
					}
					delete(srels)
				}
				_ = xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(ref.target), &srels, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
				for sr in srels {
					if sr.kind != .Table {
						continue
					}
					tbl_entry, has_tbl := zip_find(&z, sr.target)
					if !has_tbl {
						continue
					}
					tbl_bytes := zip_extract(&z, tbl_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
					td, tok := xlsx_parse_table_xml(tbl_bytes, sr.target, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
					if !tok {
						continue
					}
					defer xlsx_table_def_destroy(&td)
					if spell.ascii_eq_fold(td.name, sopts.sheet) || spell.ascii_eq_fold(td.display_name, sopts.sheet) {
						eff_rhi := td.row_hi
						if td.totals_row_count > 0 && eff_rhi > td.row_lo + u32(td.totals_row_count) {
							eff_rhi -= u32(td.totals_row_count)
						} else if td.totals_row_count > 0 && eff_rhi >= td.row_lo {
							eff_rhi = td.row_lo
						}
						tcopy := strings.clone(td.target, allocator) or_return
						if _, aerr := append(&selected, Selected_Target{
							sheet_idx         = si,
							col_offset        = u32(td.col_lo),
							col_limit         = u32(td.col_hi - td.col_lo + 1),
							row_lo            = td.row_lo,
							row_hi            = eff_rhi,
							table_target      = tcopy,
							table_header_rows = td.header_row_count,
							table_totals_rows = td.totals_row_count,
						}); aerr != nil {
							delete(tcopy, allocator)
							return aerr
						}
						found_tbl = true
						break
					}
				}
				if found_tbl {
					break
				}
			}
			if !found_tbl {
				return fault_at(0, .Sheet_Not_Found)
			}

		case .Range:
			sh_buf := make([dynamic]u8, allocator)
			defer delete(sh_buf)
			sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(sopts.sheet, &sh_buf)
			if !rok {
				return tape.Bad_Option{"sheet"}
			}
			idx := -1
			ok := false
			if has_sh {
				idx, ok = select_sheet_index(names, sh_name)
			} else if skip_hidden_sheets {
				for ref, i in refs {
					if ref.state == .Visible {
						idx, ok = i, true
						break
					}
				}
			} else {
				idx, ok = 0, true
			}
			if !ok || (skip_hidden_sheets && refs[idx].state != .Visible) {
				return fault_at(0, .Sheet_Not_Found)
			}
			append(&selected, Selected_Target{
				sheet_idx  = idx,
				col_offset = u32(clo),
				col_limit  = u32(chi - clo + 1),
				row_lo     = rlo,
				row_hi     = rhi,
			}) or_return

		case .Defined_Name:
			if len(sopts.sheet) == 0 {
				return tape.Bad_Option{"sheet"}
			}
			found_dn := false
			sh_buf := make([dynamic]u8, allocator)
			defer delete(sh_buf)
			for dn in wb_meta.defined_names {
				if !spell.ascii_eq_fold(dn.name, sopts.sheet) {
					continue
				}
				sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(dn.value, &sh_buf)
				if !rok {
					continue
				}
				idx := -1
				ok := false
				if has_sh {
					idx, ok = select_sheet_index(names, sh_name)
				} else if dn.local_sheet_id >= 0 && dn.local_sheet_id < len(refs) {
					idx, ok = dn.local_sheet_id, true
				} else {
					idx, ok = 0, true
				}
				if !ok || (skip_hidden_sheets && refs[idx].state != .Visible) {
					return fault_at(0, .Sheet_Not_Found)
				}
				append(&selected, Selected_Target{
					sheet_idx  = idx,
					col_offset = u32(clo),
					col_limit  = u32(chi - clo + 1),
					row_lo     = rlo,
					row_hi     = rhi,
				}) or_return
				found_dn = true
				break
			}
			if !found_dn {
				return fault_at(0, .Sheet_Not_Found)
			}
		}
	}

	// 5. Load optional shared strings table (from rels target if present, falling back to default path).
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
		ss_tol := xlsx_parse_shared_strings(ss_bytes, &ss, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
		ss.present = true
		if ss_tol { wb.tolerated = true }
	}

	// 5b. Load optional styles (`xl/styles.xml`) to decode Excel date/time serial cells.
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
		st_bytes := zip_extract(&z, st_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		st_tol := xlsx_parse_styles_xml(st_bytes, &styles, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
		if st_tol { wb.tolerated = true }
	}

	// 6. Parse each selected worksheet XML (and optional comments).
	total_cells := u64(0)
	for sel in selected {
		ref := refs[sel.sheet_idx]
		ws_entry, has_ws := zip_find(&z, ref.target)
		if !has_ws {
			return fault_at(0, .Bad_Workbook)
		}
		ws_bytes := zip_extract(&z, ws_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return

		nlo, nn := wb_intern(wb, ref.name, opts.budget) or_return
		tlo, tn := wb_intern(wb, ref.target, opts.budget) or_return
		tbl_lo, tbl_n := u32(0), u32(0)
		if len(sel.table_target) > 0 {
			tbl_lo, tbl_n = wb_intern(wb, sel.table_target, opts.budget) or_return
		}
		ps := Parsed_Sheet{
			name_lo                = nlo,
			name_n                 = nn,
			target_lo              = tlo,
			target_n               = tn,
			table_target_lo        = tbl_lo,
			table_target_n         = tbl_n,
			table_totals_row_count = sel.table_totals_rows,
			col_offset             = sel.col_offset,
			col_limit              = sel.col_limit,
			row_lo_bound           = sel.row_lo,
			row_hi_bound           = sel.row_hi,
			rows                   = make([dynamic]Parsed_Row, allocator),
			cells                  = make([dynamic]Cell, allocator),
			hidden_cols            = make([dynamic]u32, allocator),
			col_map                = make([dynamic]u32, allocator),
			formulas               = make([dynamic]Parsed_Formula, allocator),
			comments               = make([dynamic]Parsed_Comment, allocator),
			merges                 = make([dynamic]Parsed_Merge, allocator),
			state                  = ref.state,
		}
		if _, aerr := append(&wb.sheets, ps); aerr != nil {
			parsed_sheet_destroy(&ps)
			return aerr
		}
		sheet_ptr := &wb.sheets[len(wb.sheets) - 1]
		ws_tol := xlsx_parse_worksheet(
			ws_bytes,
			&ss,
			&styles,
			wb,
			sheet_ptr,
			sopts.no_header,
			opts.budget,
			max_depth,
			lax_utf8,
			&steps,
			step_limit,
			&total_cells,
			allocator,
		) or_return
		if ws_tol { wb.tolerated = true }

		// Load optional legacy and threaded comments linked from this worksheet's `_rels`.
		srels_path := xlsx_rels_path_for(ref.target, allocator) or_return
		defer delete(srels_path, allocator)
		if srels_entry, has_srels := zip_find(&z, srels_path); has_srels {
			srels_bytes := zip_extract(&z, srels_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
			srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
			defer {
				for sr in srels {
					delete(sr.id, allocator)
					delete(sr.target, allocator)
				}
				delete(srels)
			}
			_ = xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(ref.target), &srels, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
			has_row_bounds := sheet_ptr.row_lo_bound > 0 || sheet_ptr.row_hi_bound > 0
			has_col_bounds := sheet_ptr.col_offset > 0 || sheet_ptr.col_limit > 0
			col_lo_i := int(sheet_ptr.col_offset)
			col_hi_i := col_lo_i + int(sheet_ptr.col_limit) - 1 if sheet_ptr.col_limit > 0 else MAX_SHEET_COLS - 1
			for sr in srels {
				if sr.kind != .Comments && sr.kind != .Threaded_Comments {
					continue
				}
				ce, has_ce := zip_find(&z, sr.target)
				if !has_ce {
					continue
				}
				cbytes := zip_extract(&z, ce, &entry_buf, opts.budget, &inflated_total, allocator) or_return
				items := make([dynamic]Xlsx_Comment_Item, allocator)
				defer {
					for it in items { delete(it.text, allocator) }
					delete(items)
				}
				if sr.kind == .Comments {
					ct_ok := xlsx_parse_comments_xml(cbytes, &items, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
					if ct_ok { wb.tolerated = true }
				} else {
					ct_ok := xlsx_parse_threaded_comments_xml(cbytes, &items, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
					if ct_ok { wb.tolerated = true }
				}
				for it in items {
					if has_row_bounds && (it.row < sheet_ptr.row_lo_bound || (sheet_ptr.row_hi_bound > 0 && it.row > sheet_ptr.row_hi_bound)) {
						continue
					}
					if has_col_bounds && (it.col < col_lo_i || it.col > col_hi_i) {
						continue
					}
					clo_s, cn_s := wb_intern(wb, it.text, opts.budget) or_return
					append(&sheet_ptr.comments, Parsed_Comment{
						row_num = it.row,
						col     = u32(it.col),
						text_lo = clo_s,
						text_n  = cn_s,
					}) or_return
				}
			}
		}
	}
	return nil
}

@(private, require_results)
xlsx_parse_workbook_xml :: proc(
	xml_bytes: []u8,
	refs: ^[dynamic]Xlsx_Sheet_Ref,
	date_1904: ^bool,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
	meta: ^Xlsx_Workbook_Meta = nil,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	dn_buf := make([dynamic]u8, allocator)
	defer delete(dn_buf)

	saw_workbook := false
	in_sheets := false
	sheets_depth := 0
	in_defined_names := false
	dn_parent_depth := 0
	in_dn := false
	dn_depth := 0
	dn_name := ""
	defer delete(dn_name, allocator)
	dn_local_id := -1

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_workbook {
				return false, fault_at(0, .Bad_Workbook)
			}
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_local_name(tok.name)
			if !saw_workbook && xr.depth <= 1 {
				if loc != "workbook" {
					return false, fault_at(0, .Bad_Workbook)
				}
				saw_workbook = true
			} else if loc == "workbookPr" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
				attrs := xml_attrs(&xr)
				if d_attr, has_d := xml_find_attr(attrs, "date1904"); has_d {
					ds := xml_attr_value(d_attr, &scratch) or_return
					if ds == "1" || ds == "true" || ds == "TRUE" {
						date_1904^ = true
						if meta != nil {
							meta.date_1904 = true
						}
					}
				}
			} else if meta != nil && loc == "calcPr" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
				if fc_attr, has_fc := xml_find_attr(xml_attrs(&xr), "fullCalcOnLoad"); has_fc {
					fv := xml_attr_value(fc_attr, &scratch) or_return
					meta.full_calc_on_load = xml_bool_true(fv)
				}
			} else if meta != nil && !in_defined_names && loc == "definedNames" && !tok.self_closing && xr.depth == 2 {
				in_defined_names = true
				dn_parent_depth = xr.depth
			} else if meta != nil && in_defined_names && !in_dn && loc == "definedName" && !tok.self_closing && xr.depth == dn_parent_depth + 1 {
				attrs := xml_attrs(&xr)
				if na, has_n := xml_find_attr(attrs, "name"); has_n {
					nv := xml_attr_value(na, &scratch) or_return
					delete(dn_name, allocator)
					dn_name = ""
					dn_name = strings.clone(nv, allocator) or_return
					dn_local_id = -1
					if lsa, has_ls := xml_find_attr(attrs, "localSheetId"); has_ls {
						lsv := xml_attr_value(lsa, &scratch) or_return
						if id_v, id_ok := parse_uint_range(lsv, 0, u64(max(int))); id_ok {
							dn_local_id = int(id_v)
						}
					}
					clear(&dn_buf)
					in_dn = true
					dn_depth = xr.depth
				}
			} else if !in_sheets && loc == "sheets" && !tok.self_closing && xr.depth == 2 {
				in_sheets = true
				sheets_depth = xr.depth
			} else if in_sheets && loc == "sheet" {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if cur_depth != sheets_depth + 1 {
					continue
				}
				attrs := xml_attrs(&xr)
				name_attr, has_name := xml_find_attr(attrs, "name")
				if !has_name {
					return false, fault_at(0, .Bad_Workbook)
				}
				rid_attr, has_rid := xml_find_attr(attrs, "r:id")
				if !has_rid {
					for a in attrs {
						if xml_local_name(a.name) == "id" {
							rid_attr = a
							has_rid = true
							break
						}
					}
				}
				if !has_rid {
					return false, fault_at(0, .Bad_Workbook)
				}
				name_s := xml_attr_value(name_attr, &scratch) or_return
				name_copy, nerr := strings.clone(name_s, allocator)
				if nerr != nil { return false, nerr }
				rid_s, rerr := xml_attr_value(rid_attr, &scratch)
				if rerr != nil {
					delete(name_copy, allocator)
					return false, rerr
				}
				rid_copy, rcerr := strings.clone(rid_s, allocator)
				if rcerr != nil {
					delete(name_copy, allocator)
					return false, rcerr
				}
				sh_state := Sheet_State.Visible
				if state_attr, has_state := xml_find_attr(attrs, "state"); has_state {
					ss_val, serr := xml_attr_value(state_attr, &scratch)
					if serr != nil {
						delete(name_copy, allocator)
						delete(rid_copy, allocator)
						return false, serr
					}
					if ss_val == "hidden" {
						sh_state = .Hidden
					} else if ss_val == "veryHidden" {
						sh_state = .Very_Hidden
					}
				}
				if _, aerr := append(refs, Xlsx_Sheet_Ref{name = name_copy, rel_id = rid_copy, state = sh_state}); aerr != nil {
					delete(name_copy, allocator)
					delete(rid_copy, allocator)
					return false, aerr
				}
			}
		case .End_Elem:
			if in_dn && xr.depth < dn_depth {
				in_dn = false
				if meta != nil && len(dn_name) > 0 {
					val_cp, verr := strings.clone(string(dn_buf[:]), meta.allocator)
					if verr != nil {
						return false, verr
					}
					nm_cp, nerr := strings.clone(dn_name, meta.allocator)
					if nerr != nil {
						delete(val_cp, meta.allocator)
						return false, nerr
					}
					if _, aerr := append(&meta.defined_names, Xlsx_Defined_Name{
						name           = nm_cp,
						value          = val_cp,
						local_sheet_id = dn_local_id,
					}); aerr != nil {
						delete(nm_cp, meta.allocator)
						delete(val_cp, meta.allocator)
						return false, aerr
					}
				}
			}
			if in_defined_names && xr.depth < dn_parent_depth {
				in_defined_names = false
			}
			if in_sheets && xr.depth < sheets_depth {
				in_sheets = false
			}
		case .Text:
			if in_dn {
				xml_unescape_append(&dn_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}

@(private, require_results)
xlsx_parse_rels_xml :: proc(
	xml_bytes: []u8,
	rels: ^[dynamic]Xlsx_Rel,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		if tok.kind == .Start_Elem && xml_local_name(tok.name) == "Relationship" {
			attrs := xml_attrs(&xr)
			id_attr, has_id := xml_find_attr(attrs, "Id")
			tgt_attr, has_tgt := xml_find_attr(attrs, "Target")
			if !has_id || !has_tgt {
				continue
			}
			is_ss := false
			is_st := false
			is_cc := false
			is_vba := false
			is_pc := false
			if type_attr, has_type := xml_find_attr(attrs, "Type"); has_type {
				ts := xml_attr_value(type_attr, &scratch) or_return
				is_ss = strings.has_suffix(ts, "/sharedStrings")
				is_st = strings.has_suffix(ts, "/styles")
				is_cc = strings.has_suffix(ts, "/calcChain")
				is_vba = strings.has_suffix(ts, "/vbaProject")
				is_pc = strings.has_suffix(ts, "/pivotCacheDefinition")
			}
			id_s := xml_attr_value(id_attr, &scratch) or_return
			id_copy, ierr := strings.clone(id_s, allocator)
			if ierr != nil { return false, ierr }
			tgt_s, terr := xml_attr_value(tgt_attr, &scratch)
			if terr != nil {
				delete(id_copy, allocator)
				return false, terr
			}
			tgt_copy, tcerr := strings.clone(tgt_s, allocator)
			if tcerr != nil {
				delete(id_copy, allocator)
				return false, tcerr
			}
			if _, aerr := append(rels, Xlsx_Rel{
				id                 = id_copy,
				target             = tgt_copy,
				is_shared_strings  = is_ss,
				is_styles          = is_st,
				is_calc_chain      = is_cc,
				is_vba_project     = is_vba,
				is_pivot_cache_def = is_pc,
			}); aerr != nil {
				delete(id_copy, allocator)
				delete(tgt_copy, allocator)
				return false, aerr
			}
		}
	}
}

// Resolves a relationship target relative to `xl/` and normalizes `/` + `..` segments.
@(private, require_results)
xlsx_resolve_target :: proc(raw_target: string, allocator: runtime.Allocator) -> (resolved: string, err: tape.Error) {
	return xlsx_resolve_rel_target("xl", raw_target, allocator)
}

@(private, require_results)
xlsx_parse_shared_strings :: proc(
	xml_bytes: []u8,
	ss: ^Shared_Strings,
	budget: tape.Budget,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	in_si := false
	si_depth := 0
	in_t := false
	t_depth := 0
	in_r := false
	r_depth := 0
	phonetic_depth := 0
	si_start := u32(0)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_local_name(tok.name)
			if !in_si {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "si" && cur_depth == 2 {
					if (u64(len(ss.spans)) + 1) * size_of(Str_Span) + u64(len(ss.bytes)) > mem_limit {
						return false, tape.Exceeded{at = 0, kind = .Memory}
					}
					si_start = u32(len(ss.bytes))
					if tok.self_closing {
						append(&ss.spans, Str_Span{lo = si_start, n = 0}) or_return
					} else {
						in_si = true
						si_depth = xr.depth
					}
				}
			} else {
				if loc == "rPh" && !tok.self_closing {
					phonetic_depth += 1
				} else if phonetic_depth == 0 {
					if !in_r && loc == "r" && !tok.self_closing && xr.depth == si_depth + 1 {
						in_r = true
						r_depth = xr.depth
					} else if !in_t && loc == "t" && !tok.self_closing {
						valid_parent := (in_r && xr.depth == r_depth + 1) || (!in_r && xr.depth == si_depth + 1)
						if valid_parent {
							in_t = true
							t_depth = xr.depth
						}
					}
				}
			}
		case .End_Elem:
			if in_si {
				if in_t && xr.depth < t_depth {
					in_t = false
				}
				if in_r && xr.depth < r_depth {
					in_r = false
				}
				if phonetic_depth > 0 && xml_local_name(tok.name) == "rPh" {
					phonetic_depth -= 1
				}
				if xr.depth < si_depth {
					in_si = false
					in_t = false
					in_r = false
					phonetic_depth = 0
					n := u32(len(ss.bytes)) - si_start
					append(&ss.spans, Str_Span{lo = si_start, n = n}) or_return
				}
			}
		case .Text:
			if in_si && in_t && phonetic_depth == 0 {
				need_bytes := u64(len(ss.bytes)) + u64(len(tok.text))
				if need_bytes > u64(max(u32)) || u64(len(ss.spans)) * size_of(Str_Span) + need_bytes > mem_limit {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&ss.bytes, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}
