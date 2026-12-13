package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) archive and `content.xml` parser.

@(private) ODS_MIMETYPE     :: "application/vnd.oasis.opendocument.spreadsheet"
@(private) MAX_SPACE_REPEAT :: u64(65_536)

@(private, require_results)
ods_parse :: proc(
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

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)

	// 1. Validate `mimetype` when present.
	if mt_entry, has_mt := zip_find(&z, "mimetype"); has_mt {
		mt_bytes := zip_extract(&z, mt_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		if string(mt_bytes) != ODS_MIMETYPE {
			return fault_at(u64(mt_entry.local_offset), .Bad_Mimetype)
		}
	}

	// 2. Extract `content.xml`.
	content_entry, has_content := zip_find(&z, "content.xml")
	if !has_content {
		return fault_at(0, .Bad_Workbook)
	}
	content_bytes := zip_extract(&z, content_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return

	// 3. Resolve target sheet index if a numeric selector could match either by name or index.
	target_idx := -1
	if !sopts.all_sheets {
		if sopts.sheet == "" && .Skip_Hidden_Sheets not_in sopts.flags {
			target_idx = 0
		} else {
			names := make([dynamic]string, allocator)
			states := make([dynamic]Sheet_State, allocator)
			defer {
				for nm in names { delete(nm, allocator) }
				delete(names)
				delete(states)
			}
			ods_collect_table_names(content_bytes, &names, &states, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
			if sopts.sheet == "" {
				// Empty selector under a skip filter: first *visible* sheet (see xlsx_parse).
				target_idx = -1
				for stt, i in states {
					if stt == .Visible {
						target_idx = i
						break
					}
				}
				if target_idx < 0 {
					return fault_at(0, .Sheet_Not_Found)
				}
			} else {
				idx, ok := select_sheet_index(names[:], sopts.sheet)
				if !ok || (.Skip_Hidden_Sheets in sopts.flags && states[idx] != .Visible) {
					return fault_at(0, .Sheet_Not_Found)
				}
				target_idx = idx
			}
		}
	}

	// 4. Parse `content.xml` and materialize selected table(s).
	found_tables := 0
	tol := ods_parse_content_xml(
		content_bytes,
		wb,
		sopts.all_sheets,
		.Skip_Hidden_Sheets in sopts.flags,
		sopts.no_header,
		target_idx,
		&found_tables,
		opts.budget,
		max_depth,
		lax_utf8,
		&steps,
		step_limit,
		allocator,
	) or_return
	if tol { wb.tolerated = true }

	if !sopts.all_sheets && len(wb.sheets) == 0 {
		return fault_at(0, .Sheet_Not_Found)
	}
	return nil
}

// Collects table names and visibility states in document order. Hidden states come from
// `content.xml` table styles with `table:display="false"` seen before the body (the
// `styles.xml` limitation documented on `ods_parse_content_xml` applies here too).
@(private = "file", require_results)
ods_collect_table_names :: proc(
	xml_bytes: []u8,
	names: ^[dynamic]string,
	states: ^[dynamic]Sheet_State,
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

	styles: Ods_Style_State
	ods_style_init(&styles, false, false, allocator)
	defer ods_style_destroy(&styles)

	in_spreadsheet := false
	ss_depth := 0
	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !in_spreadsheet {
				if loc == "spreadsheet" && !tok.self_closing {
					in_spreadsheet = true
					ss_depth = xr.depth
				} else {
					ods_style_start(&styles, &xr, tok, loc, &scratch) or_return
				}
			} else if loc == "table" {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if cur_depth == ss_depth + 1 {
					attrs := xml_attrs(&xr)
					nm := ""
					if a, ok := ods_find_attr(attrs, "table:name", "name"); ok {
						nm = xml_attr_value(a, &scratch) or_return
					}
					stt := Sheet_State.Visible
					if a, ok := ods_find_attr(attrs, "table:style-name", "style-name"); ok {
						sn := xml_attr_value(a, &scratch) or_return
						if sn in styles.hidden_sheets {
							stt = .Hidden
						}
					}
					cloned, cerr := strings.clone(nm, allocator)
					if cerr != nil { return cerr }
					if _, aerr := append(names, cloned); aerr != nil {
						delete(cloned, allocator)
						return aerr
					}
					if _, aerr := append(states, stt); aerr != nil {
						return aerr
					}
				}
			}
		case .End_Elem:
			ods_style_end(&styles, xr.depth) or_return
			if in_spreadsheet && xr.depth < ss_depth {
				in_spreadsheet = false
			}
		}
	}
}

@(private = "file", require_results)
ods_parse_content_xml :: proc(
	xml_bytes: []u8,
	wb: ^Parsed_Workbook,
	all_sheets: bool,
	skip_hidden_sheets: bool,
	no_header: bool,
	target_idx: int,
	found_tables: ^int,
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

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	row_cells := make([dynamic]Cell, allocator)
	defer delete(row_cells)
	row_formulas := make([dynamic]Ods_Row_Formula, allocator)
	defer delete(row_formulas)
	row_comments := make([dynamic]Ods_Row_Comment, allocator)
	defer delete(row_comments)
	row_merges := make([dynamic]Ods_Row_Merge, allocator)
	defer delete(row_merges)
	cell_text := Ods_Cell_Text{buf = make([dynamic]u8, allocator)}
	defer delete(cell_text.buf)
	annot_text := Ods_Cell_Text{buf = make([dynamic]u8, allocator)}
	defer delete(annot_text.buf)
	val_attr_buf := make([dynamic]u8, allocator)
	defer delete(val_attr_buf)
	formula_buf := make([dynamic]u8, allocator)
	defer delete(formula_buf)

	styles: Ods_Style_State
	ods_style_init(&styles, true, true, allocator)
	defer ods_style_destroy(&styles)

	used_cell_styles := make(map[string]struct{}, 8, allocator)
	defer {
		for k in used_cell_styles { delete(k, allocator) }
		delete(used_cell_styles)
	}

	node_cell_cap := DEFAULT_MAX_CELLS
	if budget.nodes > 0 {
		node_cell_cap = min(node_cell_cap, u64(budget.nodes))
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	total_cells := u64(0)
	text_expanded := u64(0)

	saw_spreadsheet := false
	in_spreadsheet := false
	ss_depth := 0

	table_idx := 0
	in_selected_table := false
	table_depth := 0
	cur_sheet_idx := -1
	pending_blanks := pending_blanks_make(allocator)
	defer pending_blanks_destroy(&pending_blanks)
	next_row_num := u64(1)
	cur_row_num := u64(0)
	cur_row_hidden := false
	col_cursor := u64(0)

	in_row := false
	row_depth := 0
	row_rep := u64(1)
	pending_empty_cols := u64(0)

	in_cell := false
	cell_is_covered := false
	cell_depth := 0
	cell_rep := u64(1)
	cell_col_start := u64(0)
	cell_vtype := Ods_Value_Type.None
	val_attr_raw := ""
	has_val_attr := false
	in_annot := false
	annot_depth := 0

	record_ods_formula :: proc(
		wb: ^Parsed_Workbook,
		row_formulas: ^[dynamic]Ods_Row_Formula,
		col_start, rep: u64,
		raw: string,
		scratch: ^[dynamic]u8,
		budget: tape.Budget,
	) -> tape.Error {
		if col_start >= u64(MAX_SHEET_COLS) || len(raw) == 0 {
			return nil
		}
		s := strip_ods_formula_ns(raw)
		if len(s) == 0 {
			return nil
		}
		flo, fn: u32
		if s[0] == '=' {
			flo, fn = wb_intern(wb, s, budget) or_return
		} else {
			clear(scratch)
			append(scratch, '=') or_return
			append(scratch, ..transmute([]u8)s) or_return
			flo, fn = wb_intern(wb, string(scratch[:]), budget) or_return
		}
		append(row_formulas, Ods_Row_Formula{col_lo = u32(col_start), rep = rep, text_lo = flo, text_n = fn}) or_return
		return nil
	}

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_spreadsheet {
				return false, fault_at(0, .Bad_Workbook)
			}
			// Resolve used cell styles: pure date styles (a date/time data style and no
			// properties) are spelled by native date typing; anything else is dropped styling.
			for nm in used_cell_styles {
				if cs, has_def := styles.cell_styles[nm]; has_def && !cs.has_props {
					if cs.data_name == "" || cs.data_name in styles.date_data {
						continue
					}
				}
				wb.has_styles = true
				break
			}
			return xr.tolerated, nil
		}

		#partial switch tok.kind {
		case .Start_Elem:
			if in_cell && cell_is_covered {
				continue
			}
			loc := xml_tok_local(tok)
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

			if !in_selected_table {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "table" && cur_depth == ss_depth + 1 {
					idx := table_idx
					table_idx += 1
					found_tables^ = table_idx
					if all_sheets || idx == target_idx {
						attrs := xml_attrs(&xr)
						sheet_state := Sheet_State.Visible
						if a, ok := ods_find_attr(attrs, "table:style-name", "style-name"); ok {
							sn := xml_attr_value(a, &scratch) or_return
							if sn in styles.hidden_sheets {
								sheet_state = .Hidden
							}
						}
						if skip_hidden_sheets && sheet_state != .Visible {
							continue
						}
						nm := ""
						if a, ok := ods_find_attr(attrs, "table:name", "name"); ok {
							nm = xml_attr_value(a, &scratch) or_return
						}
						nlo, nn := wb_intern(wb, nm, budget) or_return
						idx_buf: [24]u8
						idx_k := spell.put_i64(raw_data(idx_buf[:]), i64(idx))
						tlo, tn := wb_intern(wb, string(idx_buf[:idx_k]), budget) or_return
						ps := Parsed_Sheet{
							name_lo     = nlo,
							name_n      = nn,
							target_lo   = tlo,
							target_n    = tn,
							rows        = make([dynamic]Parsed_Row, allocator),
							cells       = make([dynamic]Cell, allocator),
							hidden_cols = make([dynamic]u32, allocator),
							col_map     = make([dynamic]u32, allocator),
							formulas    = make([dynamic]Parsed_Formula, allocator),
							comments    = make([dynamic]Parsed_Comment, allocator),
							merges      = make([dynamic]Parsed_Merge, allocator),
							state       = sheet_state,
						}
						if _, aerr := append(&wb.sheets, ps); aerr != nil {
							parsed_sheet_destroy(&ps)
							return false, aerr
						}
						cur_sheet_idx = len(wb.sheets) - 1
						pending_blanks_clear(&pending_blanks)
						next_row_num = 1
						col_cursor = 0
						if !tok.self_closing {
							in_selected_table = true
							table_depth = xr.depth
						}
					}
				}
				continue
			}

			if !in_row {
				if loc == "table-column" {
					// Column definitions advance the column cursor; direct `table:visibility` (ODF 1.2 §19.754)
					// or a hidden column style marks its span.
					crep, chidden := ods_parse_col_attrs(xml_attrs(&xr), &styles.hidden_cols, &scratch) or_return
					if chidden && col_cursor < u64(MAX_SHEET_COLS) {
						ps := &wb.sheets[cur_sheet_idx]
						cap_cols := u64(MAX_SHEET_COLS)
						end_col := cap_cols if crep > cap_cols - col_cursor else col_cursor + crep
						for cidx in col_cursor ..< end_col {
							if u64(len(ps.hidden_cols)) >= cap_cols {
								return false, tape.Exceeded{at = 0, kind = .Memory}
							}
							append(&ps.hidden_cols, u32(cidx)) or_return
						}
					}
					col_cap := u64(MAX_SHEET_COLS) + 1
					if crep > col_cap - col_cursor {
						col_cursor = col_cap
					} else {
						col_cursor += crep
					}
				} else if loc == "table-row" {
					rep, rhidden := ods_parse_row_attrs(xml_attrs(&xr), &styles.hidden_rows, &scratch) or_return
					row_start := next_row_num
					row_cap := u64(max(u32)) + 2
					if rep > row_cap - next_row_num {
						next_row_num = row_cap
					} else {
						next_row_num += rep
					}
					if tok.self_closing {
						ps := &wb.sheets[cur_sheet_idx]
						if len(ps.rows) > 0 || no_header {
							pending_blanks_push(&pending_blanks, u64(len(ps.rows)), row_start, rep, rhidden, ps.max_cols, no_header, node_cell_cap, total_cells, budget) or_return
						} else if rhidden {
							wb.has_hidden_blanks = true
						}
					} else {
						in_row = true
						row_depth = xr.depth
						row_rep = rep
						cur_row_num = row_start
						cur_row_hidden = rhidden
						pending_empty_cols = 0
						clear(&row_cells)
						clear(&row_formulas)
						clear(&row_comments)
						clear(&row_merges)
					}
				}
				continue
			}

			if !in_cell {
				is_cov := loc == "covered-table-cell"
				if loc == "table-cell" || is_cov {
					ca := ods_read_cell_attrs(xml_attrs(&xr), is_cov, &scratch, &val_attr_buf, &formula_buf) or_return
					c_start := u64(len(row_cells)) + pending_empty_cols
					if ca.has_formula {
						wb.has_formulas = true
						record_ods_formula(wb, &row_formulas, c_start, ca.rep, ca.formula_raw, &scratch, budget) or_return
					}
					if ca.has_style && len(ca.style_name) > 0 && !(ca.style_name in used_cell_styles) {
						reserve(&used_cell_styles, len(used_cell_styles) + 1) or_return
						used_cell_styles[strings.clone(ca.style_name, allocator) or_return] = {}
					}
					if ca.col_span > 1 || ca.row_span > 1 {
						wb.has_merges = true
						if !is_cov && c_start < u64(MAX_SHEET_COLS) {
							append(&row_merges, Ods_Row_Merge{
								col_lo   = u32(c_start),
								rep      = ca.rep,
								col_span = ca.col_span,
								row_span = ca.row_span,
							}) or_return
						}
					}
					if tok.self_closing {
						cell := Cell{kind = .Empty}
						if !is_cov {
							cell = ods_finish_cell(wb, ca.vtype, ca.val_attr_raw, ca.has_val_attr, "", false, budget) or_return
						}
						ods_append_cell(&row_cells, &pending_empty_cols, cell, ca.rep, node_cell_cap, total_cells, budget) or_return
					} else {
						in_cell = true
						cell_is_covered = is_cov
						cell_depth = xr.depth
						cell_rep = ca.rep
						cell_col_start = c_start
						cell_vtype = ca.vtype
						val_attr_raw = ca.val_attr_raw
						has_val_attr = ca.has_val_attr
						in_annot = false
						ods_cell_text_reset(&cell_text)
					}
				}
				continue
			}

			// Inside `<table:table-cell>`.
			if in_annot {
				ods_cell_text_start(&annot_text, &xr, tok, loc, annot_depth, &scratch, &text_expanded, mem_limit, budget) or_return
			} else {
				cur_d := xr.depth + (1 if tok.self_closing else 0)
				if loc == "annotation" && cur_d == cell_depth + 1 {
					if !tok.self_closing {
						in_annot = true
						annot_depth = xr.depth
						ods_cell_text_reset(&annot_text)
					}
				} else if !has_val_attr {
					ods_cell_text_start(&cell_text, &xr, tok, loc, cell_depth, &scratch, &text_expanded, mem_limit, budget) or_return
				}
			}

		case .End_Elem:
			ods_style_end(&styles, xr.depth) or_return
			if in_annot {
				if annot_text.in_p && xr.depth < annot_text.p_depth {
					annot_text.in_p = false
				}
				if xr.depth < annot_depth {
					in_annot = false
					astr := ods_cell_text_str(&annot_text)
					if len(astr) > 0 && cell_col_start < u64(MAX_SHEET_COLS) {
						clo, cn := wb_intern(wb, astr, budget) or_return
						append(&row_comments, Ods_Row_Comment{
							col_lo  = u32(cell_col_start),
							rep     = cell_rep,
							text_lo = clo,
							text_n  = cn,
						}) or_return
					}
				}
			} else if cell_text.in_p && xr.depth < cell_text.p_depth {
				cell_text.in_p = false
			}
			if in_cell && xr.depth < cell_depth {
				in_cell = false
				in_annot = false
				cell := Cell{kind = .Empty}
				if !cell_is_covered {
					cell = ods_finish_cell(wb, cell_vtype, val_attr_raw, has_val_attr, ods_cell_text_str(&cell_text), cell_text.p_count > 0, budget) or_return
				}
				ods_append_cell(&row_cells, &pending_empty_cols, cell, cell_rep, node_cell_cap, total_cells, budget) or_return
			}
			if in_row && xr.depth < row_depth {
				in_row = false
				ps := &wb.sheets[cur_sheet_idx]
				ods_flush_row(
					ps, row_cells[:], row_rep, &pending_blanks, no_header, node_cell_cap, mem_limit,
					&total_cells, budget, steps, step_limit, cur_row_num, cur_row_hidden, wb,
					row_formulas[:], row_comments[:], row_merges[:],
				) or_return
			}
			if in_selected_table && xr.depth < table_depth {
				in_selected_table = false
				if pending_blanks.any_hidden {
					wb.has_hidden_blanks = true // trailing hidden blanks are dropped, but seen
				}
				pending_blanks_clear(&pending_blanks)
			}
			if in_spreadsheet && xr.depth < ss_depth {
				in_spreadsheet = false
			}

		case .Text:
			if in_cell && !cell_is_covered {
				if in_annot {
					if annot_text.in_p {
						text_accum_push(&annot_text.raw, &annot_text.has_raw, &annot_text.buf, tok, mem_limit) or_return
					}
				} else if cell_text.in_p && !has_val_attr {
					text_accum_push(&cell_text.raw, &cell_text.has_raw, &cell_text.buf, tok, mem_limit) or_return
				}
			}
		}
	}
}
