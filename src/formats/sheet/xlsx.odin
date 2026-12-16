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

@(private)
Xlsx_Selected_Target :: struct {
	sheet_idx:         int,
	col_offset:        u32,
	col_limit:         u32,
	row_lo:            u32,
	row_hi:            u32,
	table_target:      string,
	table_header_rows: int,
	table_totals_rows: int,
	table_columns:     []string,
}

@(private)
Xlsx_Open_Ctx :: struct {
	z:              Zip_Archive,
	entry_buf:      [dynamic]u8,
	refs:           [dynamic]Xlsx_Sheet_Ref,
	selected:       [dynamic]Xlsx_Selected_Target,
	ss:             Shared_Strings,
	styles:         Xlsx_Styles,
	max_depth:      u64,
	lax_utf8:       bool,
	steps:          u64,
	step_limit:     u64,
	inflated_total:    u64,
	date_1904:         bool,
	tolerated:         bool,
	has_defined_names: bool,
	allocator:         runtime.Allocator,
}

@(private)
xlsx_open_ctx_destroy :: proc(ctx: ^Xlsx_Open_Ctx) {
	if ctx == nil {
		return
	}
	a := ctx.allocator
	xlsx_styles_destroy(&ctx.styles)
	shared_strings_destroy(&ctx.ss)
	for st in ctx.selected {
		delete(st.table_target, a)
		for tc in st.table_columns { delete(tc, a) }
		delete(st.table_columns, a)
	}
	delete(ctx.selected)
	for r in ctx.refs {
		delete(r.name, a)
		delete(r.rel_id, a)
		delete(r.target, a)
	}
	delete(ctx.refs)
	delete(ctx.entry_buf)
	zip_destroy(&ctx.z)
	ctx^ = {}
}

@(private)
xlsx_destroy_sheet_rels :: proc(srels: ^[dynamic]Xlsx_Sheet_Rel, allocator: runtime.Allocator) {
	for sr in srels^ {
		delete(sr.id, allocator)
		delete(sr.target, allocator)
	}
	delete(srels^)
}

@(private, require_results)
xlsx_load_sheet_rels :: proc(
	z: ^Zip_Archive,
	sheet_target: string,
	entry_buf: ^[dynamic]u8,
	srels: ^[dynamic]Xlsx_Sheet_Rel,
	budget: tape.Budget,
	inflated_total: ^u64,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (found: bool, tolerated: bool, err: tape.Error) {
	srels_path := xlsx_rels_path_for(sheet_target, allocator) or_return
	defer delete(srels_path, allocator)
	srels_entry, has_srels := zip_find(z, srels_path)
	if !has_srels {
		return false, false, nil
	}
	srels_bytes := zip_extract(z, srels_entry, entry_buf, budget, inflated_total, allocator) or_return
	tol := xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(sheet_target), srels, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	return true, tol, nil
}

@(private, require_results)
xlsx_load_comments_part :: proc(
	z: ^Zip_Archive,
	sr: Xlsx_Sheet_Rel,
	entry_buf: ^[dynamic]u8,
	items: ^[dynamic]Xlsx_Comment_Item,
	budget: tape.Budget,
	inflated_total: ^u64,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (found: bool, tolerated: bool, err: tape.Error) {
	ce, has_ce := zip_find(z, sr.target)
	if !has_ce {
		return false, false, nil
	}
	cbytes := zip_extract(z, ce, entry_buf, budget, inflated_total, allocator) or_return
	if sr.kind == .Comments {
		tol := xlsx_parse_comments_xml(cbytes, items, budget, max_depth, lax_utf8, steps, step_limit, allocator) or_return
		return true, tol, nil
	}
	tol := xlsx_parse_threaded_comments_xml(cbytes, items, budget, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	return true, tol, nil
}

@(private, require_results)
xlsx_open_ctx :: proc(
	src: []u8,
	opts: Options,
	allocator: runtime.Allocator,
	wb_meta_out: ^Xlsx_Workbook_Meta = nil,
	inspect_info: ^Workbook_Info = nil,
) -> (res: Xlsx_Open_Ctx, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	ctx := Xlsx_Open_Ctx{
		max_depth  = tape.read_depth(opts),
		lax_utf8   = .Invalid_Utf8 in opts.tolerate,
		step_limit = opts.budget.steps,
		allocator  = allocator,
	}
	ctx_ok := false
	defer if !ctx_ok {
		xlsx_open_ctx_destroy(&ctx)
	}

	ctx.z = zip_open(src, opts.budget, allocator, &ctx.steps) or_return

	ct_entry, has_ct := zip_find(&ctx.z, "[Content_Types].xml")
	if !has_ct {
		return {}, fault_at(0, .Bad_Workbook)
	}
	wb_entry, has_wb := zip_find(&ctx.z, "xl/workbook.xml")
	if !has_wb {
		return {}, fault_at(0, .Bad_Workbook)
	}
	rels_entry, has_rels := zip_find(&ctx.z, "xl/_rels/workbook.xml.rels")
	if !has_rels {
		return {}, fault_at(0, .Bad_Workbook)
	}

	ctx.entry_buf = make([dynamic]u8, allocator)
	ctx.refs = make([dynamic]Xlsx_Sheet_Ref, allocator)
	ctx.selected = make([dynamic]Xlsx_Selected_Target, allocator)

	// 1. Validate `[Content_Types].xml`.
	ct_bytes := zip_extract(&ctx.z, ct_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
	ct_tol := xml_validate_well_formed(ct_bytes, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
	if ct_tol { ctx.tolerated = true }

	// 2. Parse `xl/workbook.xml` for sheet list in document order.
	wb_bytes := zip_extract(&ctx.z, wb_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
	local_wb_meta: Xlsx_Workbook_Meta
	if wb_meta_out == nil && sopts.selector == .Defined_Name && inspect_info == nil {
		xlsx_workbook_meta_init(&local_wb_meta, allocator)
	}
	defer xlsx_workbook_meta_destroy(&local_wb_meta)
	meta_ptr := wb_meta_out if wb_meta_out != nil else (&local_wb_meta if (sopts.selector == .Defined_Name && inspect_info == nil) else nil)
	wb_tol := xlsx_parse_workbook_xml(wb_bytes, &ctx.refs, &ctx.date_1904, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator, meta_ptr, &ctx.has_defined_names) or_return
	if wb_tol { ctx.tolerated = true }
	if inspect_info != nil {
		inspect_info.date_1904 = ctx.date_1904
		if meta_ptr != nil {
			inspect_info.full_calc_on_load = meta_ptr.full_calc_on_load
		}
	}

	// 3. Parse `xl/_rels/workbook.xml.rels` and resolve sheet + sharedStrings + styles target paths.
	rels_bytes := zip_extract(&ctx.z, rels_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
	rels := make([dynamic]Xlsx_Rel, allocator)
	defer {
		for r in rels {
			delete(r.id, allocator)
			delete(r.target, allocator)
		}
		delete(rels)
	}
	rels_tol := xlsx_parse_rels_xml(rels_bytes, &rels, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
	if rels_tol { ctx.tolerated = true }

	ss_target := ""
	defer delete(ss_target, allocator)
	styles_target := ""
	defer delete(styles_target, allocator)
	for rel in rels {
		if rel.is_shared_strings && len(ss_target) == 0 {
			if resolved, rerr := xlsx_resolve_target(rel.target, allocator); rerr == nil {
				ss_target = resolved
			} else if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
				return {}, ae
			}
		}
		if rel.is_styles && len(styles_target) == 0 {
			if resolved, rerr := xlsx_resolve_target(rel.target, allocator); rerr == nil {
				styles_target = resolved
			} else if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
				return {}, ae
			}
		}
		if inspect_info != nil {
			if rel.is_vba_project { inspect_info.has_macros = true }
			if rel.is_calc_chain { inspect_info.has_calc_chain = true }
			if rel.is_pivot_cache_def { inspect_info.pivot_cache_count += 1 }
		}
	}
	if inspect_info != nil {
		if !inspect_info.has_macros {
			if _, has_vba := zip_find(&ctx.z, "xl/vbaProject.bin"); has_vba {
				inspect_info.has_macros = true
			}
		}
		if !inspect_info.has_calc_chain {
			if _, has_cc := zip_find(&ctx.z, "xl/calcChain.xml"); has_cc {
				inspect_info.has_calc_chain = true
			}
		}
	}

	for &ref in ctx.refs {
		found := false
		for rel in rels {
			if rel.id == ref.rel_id {
				ref.target = xlsx_resolve_target(rel.target, allocator) or_return
				found = true
				break
			}
		}
		if !found {
			return {}, fault_at(0, .Bad_Workbook)
		}
	}

	// 4. Determine which sheets (and optional Table/Range/Defined_Name bounds) to read.
	skip_hidden_sheets := .Skip_Hidden_Sheets in sopts.flags
	if inspect_info != nil {
		// Inspect selects sheets directly after loading sharedStrings and styles.
	} else if sopts.all_sheets {
		for i in 0 ..< len(ctx.refs) {
			if skip_hidden_sheets && ctx.refs[i].state != .Visible {
				continue
			}
			append(&ctx.selected, Xlsx_Selected_Target{sheet_idx = i}) or_return
		}
	} else {
		if len(ctx.refs) == 0 {
			return {}, fault_at(0, .Sheet_Not_Found)
		}
		names, nerr := make([]string, len(ctx.refs), allocator)
		if nerr != nil { return {}, nerr }
		defer delete(names, allocator)
		for ref, i in ctx.refs {
			names[i] = ref.name
		}

		switch sopts.selector {
		case .Sheet:
			idx, ok := select_sheet_index(names, sopts.sheet)
			if sopts.sheet == "" && skip_hidden_sheets {
				idx, ok = -1, false
				for ref, i in ctx.refs {
					if ref.state == .Visible {
						idx, ok = i, true
						break
					}
				}
			}
			if !ok || (skip_hidden_sheets && ctx.refs[idx].state != .Visible) {
				return {}, fault_at(0, .Sheet_Not_Found)
			}
			append(&ctx.selected, Xlsx_Selected_Target{sheet_idx = idx}) or_return

		case .Table:
			if len(sopts.sheet) == 0 {
				return {}, tape.Bad_Option{"sheet"}
			}
			found_tbl := false
			for ref, si in ctx.refs {
				if skip_hidden_sheets && ref.state != .Visible {
					continue
				}
				srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
				defer xlsx_destroy_sheet_rels(&srels, allocator)
				has_srels, sr_tol := xlsx_load_sheet_rels(&ctx.z, ref.target, &ctx.entry_buf, &srels, opts.budget, &ctx.inflated_total, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
				if !has_srels {
					continue
				}
				if sr_tol { ctx.tolerated = true }
				for sr in srels {
					if sr.kind != .Table {
						continue
					}
					tbl_entry, has_tbl := zip_find(&ctx.z, sr.target)
					if !has_tbl {
						continue
					}
					tbl_bytes := zip_extract(&ctx.z, tbl_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
					td, tok := xlsx_parse_table_xml(tbl_bytes, sr.target, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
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
						tcols: []string
						if td.header_row_count == 0 && len(td.columns) > 0 {
							cols_slice, cerr := make([]string, len(td.columns), allocator)
							if cerr != nil {
								delete(tcopy, allocator)
								return {}, cerr
							}
							for cn, ci in td.columns {
								cp, cperr := strings.clone(cn, allocator)
								if cperr != nil {
									for j in 0 ..< ci { delete(cols_slice[j], allocator) }
									delete(cols_slice, allocator)
									delete(tcopy, allocator)
									return {}, cperr
								}
								cols_slice[ci] = cp
							}
							tcols = cols_slice
						}
						if _, aerr := append(&ctx.selected, Xlsx_Selected_Target{
							sheet_idx         = si,
							col_offset        = u32(td.col_lo),
							col_limit         = u32(td.col_hi - td.col_lo + 1),
							row_lo            = td.row_lo,
							row_hi            = eff_rhi,
							table_target      = tcopy,
							table_header_rows = td.header_row_count,
							table_totals_rows = td.totals_row_count,
							table_columns     = tcols,
						}); aerr != nil {
							delete(tcopy, allocator)
							for tc in tcols { delete(tc, allocator) }
							delete(tcols, allocator)
							return {}, aerr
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
				return {}, fault_at(0, .Sheet_Not_Found)
			}

		case .Range:
			sh_buf := make([dynamic]u8, allocator)
			defer delete(sh_buf)
			sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(sopts.sheet, &sh_buf, allow_open = true)
			if !rok {
				return {}, tape.Bad_Option{"sheet"}
			}
			idx := -1
			ok := false
			if has_sh {
				idx, ok = select_sheet_index(names, sh_name)
			} else if skip_hidden_sheets {
				for ref, i in ctx.refs {
					if ref.state == .Visible {
						idx, ok = i, true
						break
					}
				}
			} else {
				idx, ok = 0, true
			}
			if !ok || (skip_hidden_sheets && ctx.refs[idx].state != .Visible) {
				return {}, fault_at(0, .Sheet_Not_Found)
			}
			col_lim := u32(chi - clo + 1) if chi >= clo else u32(0)
			append(&ctx.selected, Xlsx_Selected_Target{
				sheet_idx  = idx,
				col_offset = u32(clo),
				col_limit  = col_lim,
				row_lo     = rlo,
				row_hi     = rhi,
			}) or_return

		case .Defined_Name:
			if len(sopts.sheet) == 0 {
				return {}, tape.Bad_Option{"sheet"}
			}
			found_dn := false
			sh_buf := make([dynamic]u8, allocator)
			defer delete(sh_buf)
			for dn in local_wb_meta.defined_names {
				if !spell.ascii_eq_fold(dn.name, sopts.sheet) {
					continue
				}
				sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(dn.value, &sh_buf, allow_open = true)
				if !rok {
					continue
				}
				idx := -1
				ok := false
				if has_sh {
					idx, ok = select_sheet_index(names, sh_name)
				} else if dn.local_sheet_id >= 0 && dn.local_sheet_id < len(ctx.refs) {
					idx, ok = dn.local_sheet_id, true
				} else {
					idx, ok = 0, true
				}
				if !ok || (skip_hidden_sheets && ctx.refs[idx].state != .Visible) {
					return {}, fault_at(0, .Sheet_Not_Found)
				}
				col_lim := u32(chi - clo + 1) if chi >= clo else u32(0)
				append(&ctx.selected, Xlsx_Selected_Target{
					sheet_idx  = idx,
					col_offset = u32(clo),
					col_limit  = col_lim,
					row_lo     = rlo,
					row_hi     = rhi,
				}) or_return
				found_dn = true
				break
			}
			if !found_dn {
				return {}, fault_at(0, .Sheet_Not_Found)
			}
		}
	}

	// 5. Load optional shared strings table.
	ctx.ss = Shared_Strings{
		bytes     = make([dynamic]u8, allocator),
		spans     = make([dynamic]Str_Span, allocator),
		allocator = allocator,
	}
	ss_entry: ^Zip_Entry
	has_ss: bool
	if len(ss_target) > 0 {
		ss_entry, has_ss = zip_find(&ctx.z, ss_target)
	}
	if !has_ss {
		ss_entry, has_ss = zip_find(&ctx.z, "xl/sharedStrings.xml")
	}
	if has_ss {
		ss_bytes := zip_extract(&ctx.z, ss_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
		ss_tol := xlsx_parse_shared_strings(ss_bytes, &ctx.ss, opts.budget, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
		ctx.ss.present = true
		if ss_tol { ctx.tolerated = true }
	}

	// 5b. Load optional styles (`xl/styles.xml`) to decode Excel date/time serial cells.
	ctx.styles = Xlsx_Styles{
		xf_kinds  = make([dynamic]Xlsx_Date_Kind, allocator),
		xf_styled = make([dynamic]bool, allocator),
		date_1904 = ctx.date_1904,
	}
	st_entry: ^Zip_Entry
	has_st: bool
	if len(styles_target) > 0 {
		st_entry, has_st = zip_find(&ctx.z, styles_target)
	}
	if !has_st {
		st_entry, has_st = zip_find(&ctx.z, "xl/styles.xml")
	}
	if has_st {
		st_bytes := zip_extract(&ctx.z, st_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
		st_tol := xlsx_parse_styles_xml(st_bytes, &ctx.styles, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
		if st_tol { ctx.tolerated = true }
	}

	ctx_ok = true
	return ctx, nil
}

@(private, require_results)
xlsx_parse :: proc(
	src: []u8,
	opts: Options,
	wb: ^Parsed_Workbook,
	allocator: runtime.Allocator,
) -> tape.Error {
	sopts := sheet_opts_of(opts)
	ctx := xlsx_open_ctx(src, opts, allocator) or_return
	defer xlsx_open_ctx_destroy(&ctx)

	wb.date_1904 = ctx.date_1904
	if ctx.tolerated { wb.tolerated = true }
	if len(ctx.selected) > 0 && ctx.has_defined_names {
		wb.has_defined_names = true
	}
	z := &ctx.z
	entry_buf := &ctx.entry_buf
	refs := ctx.refs[:]
	selected := ctx.selected[:]
	ss := &ctx.ss
	styles := &ctx.styles
	max_depth := ctx.max_depth
	lax_utf8 := ctx.lax_utf8
	steps := &ctx.steps
	step_limit := ctx.step_limit
	inflated_total := &ctx.inflated_total

	// 6. Parse each selected worksheet XML (and optional comments).
	total_cells := u64(0)
	for sel in selected {
		ref := refs[sel.sheet_idx]
		ws_entry, has_ws := zip_find(z, ref.target)
		if !has_ws {
			return fault_at(0, .Bad_Workbook)
		}
		ws_bytes := zip_extract(z, ws_entry, entry_buf, opts.budget, inflated_total, allocator) or_return

		nlo, nn := wb_intern(wb, ref.name, opts.budget) or_return
		tlo, tn := wb_intern(wb, ref.target, opts.budget) or_return
		tbl_lo, tbl_n := u32(0), u32(0)
		if len(sel.table_target) > 0 {
			tbl_lo, tbl_n = wb_intern(wb, sel.table_target, opts.budget) or_return
		}
		tbl_cols := make([dynamic]Cell_Span, 0, len(sel.table_columns), allocator)
		for cn in sel.table_columns {
			clo, cn_len, ierr := wb_intern(wb, cn, opts.budget)
			if ierr != nil {
				delete(tbl_cols)
				return ierr
			}
			if _, aerr := append(&tbl_cols, Cell_Span{lo = clo, n = cn_len}); aerr != nil {
				delete(tbl_cols)
				return aerr
			}
		}
		ps := Parsed_Sheet{
			name_lo                = nlo,
			name_n                 = nn,
			target_lo              = tlo,
			target_n               = tn,
			table_target_lo        = tbl_lo,
			table_target_n         = tbl_n,
			table_totals_row_count = sel.table_totals_rows,
			table_no_header_row    = len(sel.table_target) > 0 && sel.table_header_rows == 0,
			table_columns          = tbl_cols,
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
			links                  = make([dynamic]Parsed_Link, allocator),
			raw_hyperlinks         = make([dynamic]Raw_Hyperlink, allocator),
			state                  = ref.state,
		}
		if _, aerr := append(&wb.sheets, ps); aerr != nil {
			parsed_sheet_destroy(&ps)
			return aerr
		}
		sheet_ptr := &wb.sheets[len(wb.sheets) - 1]
		ws_tol := xlsx_parse_worksheet(
			ws_bytes,
			ss,
			styles,
			wb,
			sheet_ptr,
			sopts.no_header,
			opts.budget,
			max_depth,
			lax_utf8,
			steps,
			step_limit,
			&total_cells,
			allocator,
		) or_return
		if ws_tol { wb.tolerated = true }

		// Load optional legacy/threaded comments and hyperlink targets linked from this worksheet's `_rels`.
		srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
		defer xlsx_destroy_sheet_rels(&srels, allocator)
		has_row_bounds := sheet_ptr.row_lo_bound > 0 || sheet_ptr.row_hi_bound > 0
		has_col_bounds := sheet_ptr.col_offset > 0 || sheet_ptr.col_limit > 0
		col_lo_i := int(sheet_ptr.col_offset)
		col_hi_i := col_lo_i + int(sheet_ptr.col_limit) - 1 if sheet_ptr.col_limit > 0 else MAX_SHEET_COLS - 1
		if has_srels, sr_tol := xlsx_load_sheet_rels(z, ref.target, entry_buf, &srels, opts.budget, inflated_total, max_depth, lax_utf8, steps, step_limit, allocator) or_return; has_srels {
			if sr_tol { wb.tolerated = true }
			for sr in srels {
				if sr.kind != .Comments && sr.kind != .Threaded_Comments {
					continue
				}
				items := make([dynamic]Xlsx_Comment_Item, allocator)
				defer {
					for it in items { delete(it.text, allocator) }
					delete(items)
				}
				found_c, ct_ok := xlsx_load_comments_part(z, sr, entry_buf, &items, opts.budget, inflated_total, max_depth, lax_utf8, steps, step_limit, allocator) or_return
				if !found_c {
					continue
				}
				if ct_ok { wb.tolerated = true }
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
		if len(sheet_ptr.raw_hyperlinks) > 0 {
			url_buf := make([dynamic]u8, allocator)
			defer delete(url_buf)
			for rh in sheet_ptr.raw_hyperlinks {
				target := ""
				if rh.rel_n > 0 {
					rid := wb_str(wb, rh.rel_lo, rh.rel_n)
					for sr in srels {
						if sr.kind == .Hyperlink && sr.id == rid {
							target = sr.target
							break
						}
					}
				}
				loc_s := wb_str(wb, rh.loc_lo, rh.loc_n) if rh.loc_n > 0 else ""
				if len(target) == 0 && len(loc_s) == 0 { continue }
				clear(&url_buf)
				if len(target) > 0 {
					append(&url_buf, ..transmute([]u8)target) or_return
				}
				if len(loc_s) > 0 {
					append(&url_buf, '#') or_return
					append(&url_buf, ..transmute([]u8)loc_s) or_return
				}
				ulo, un := wb_intern(wb, string(url_buf[:]), opts.budget) or_return
				r_lo := max(rh.row_lo, sheet_ptr.row_lo_bound if has_row_bounds else u32(1))
				r_hi := min(rh.row_hi, sheet_ptr.row_hi_bound if (has_row_bounds && sheet_ptr.row_hi_bound > 0) else rh.row_hi)
				c_lo := max(rh.col_lo, u32(col_lo_i) if has_col_bounds else u32(0))
				c_hi := min(rh.col_hi, u32(col_hi_i) if has_col_bounds else rh.col_hi)
				// Cap per-hyperlink expansion so a malicious `A1:XFD1048576` hyperlink cannot blow up memory.
				cells_added := u64(0)
				for rn in r_lo ..= r_hi {
					for cc in c_lo ..= c_hi {
						if cells_added >= 4096 { break }
						append(&sheet_ptr.links, Parsed_Link{row_num = rn, col = cc, text_lo = ulo, text_n = un}) or_return
						cells_added += 1
					}
					if cells_added >= 4096 { break }
				}
			}
			clear(&sheet_ptr.raw_hyperlinks)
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
	has_defined_names: ^bool = nil,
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
			} else if !in_defined_names && loc == "definedNames" && !tok.self_closing && xr.depth == 2 {
				in_defined_names = true
				dn_parent_depth = xr.depth
			} else if in_defined_names && !in_dn && loc == "definedName" && (xr.depth + (1 if tok.self_closing else 0)) == dn_parent_depth + 1 {
				if has_defined_names != nil {
					has_defined_names^ = true
				}
				if meta != nil && !tok.self_closing {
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
