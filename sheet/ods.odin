package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) archive & `content.xml` structural parser.
// Cell attribute decoding, cell materialization, and row flushing live in `ods_cells.odin`.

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
		if sopts.sheet == "" {
			target_idx = 0
		} else {
			names := make([dynamic]string, allocator)
			defer {
				for nm in names { delete(nm, allocator) }
				delete(names)
			}
			ods_collect_table_names(content_bytes, &names, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
			idx, ok := select_sheet_index(names[:], sopts.sheet)
			if !ok {
				return fault_at(0, .Sheet_Not_Found)
			}
			target_idx = idx
		}
	}

	// 4. Parse `content.xml` and materialize selected table(s).
	found_tables := 0
	tol := ods_parse_content_xml(
		content_bytes,
		wb,
		sopts.all_sheets,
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

@(private = "file", require_results)
ods_collect_table_names :: proc(
	xml_bytes: []u8,
	names: ^[dynamic]string,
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
			if !in_spreadsheet && loc == "spreadsheet" && !tok.self_closing {
				in_spreadsheet = true
				ss_depth = xr.depth
			} else if in_spreadsheet && loc == "table" {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if cur_depth == ss_depth + 1 {
					nm := ""
					if a, ok := ods_find_attr(xml_attrs(&xr), "table:name", "name"); ok {
						nm = xml_attr_value(a, &scratch) or_return
					}
					cloned, cerr := strings.clone(nm, allocator)
					if cerr != nil { return cerr }
					if _, aerr := append(names, cloned); aerr != nil {
						delete(cloned, allocator)
						return aerr
					}
				}
			}
		case .End_Elem:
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
	text_buf := make([dynamic]u8, allocator)
	defer delete(text_buf)
	val_attr_buf := make([dynamic]u8, allocator)
	defer delete(val_attr_buf)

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
	pending_empty_rows := u64(0)

	in_row := false
	row_depth := 0
	row_rep := u64(1)
	pending_empty_cols := u64(0)

	in_cell := false
	cell_is_covered := false
	cell_depth := 0
	cell_rep := u64(1)
	cell_vtype := Ods_Value_Type.None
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
				return false, fault_at(0, .Bad_Workbook)
			}
			return xr.tolerated, nil
		}

		#partial switch tok.kind {
		case .Start_Elem:
			if in_cell && (cell_is_covered || has_val_attr) {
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
						nm := ""
						if a, ok := ods_find_attr(xml_attrs(&xr), "table:name", "name"); ok {
							nm = xml_attr_value(a, &scratch) or_return
						}
						nlo, nn := wb_intern(wb, nm, budget) or_return
						ps := Parsed_Sheet{
							name_lo = nlo,
							name_n  = nn,
							rows    = make([dynamic]Parsed_Row, allocator),
							cells   = make([dynamic]Cell, allocator),
						}
						if _, aerr := append(&wb.sheets, ps); aerr != nil {
							delete(ps.rows)
							delete(ps.cells)
							return false, aerr
						}
						cur_sheet_idx = len(wb.sheets) - 1
						pending_empty_rows = 0
						if !tok.self_closing {
							in_selected_table = true
							table_depth = xr.depth
						}
					}
				}
				continue
			}

			if !in_row {
				if loc == "table-row" {
					rep := u64(1)
					if a, ok := ods_find_attr(xml_attrs(&xr), "table:number-rows-repeated", "number-rows-repeated"); ok {
						rs := xml_attr_value(a, &scratch) or_return
						r_u64, rok := parse_uint_range(rs, 1, max(u64))
						if !rok {
							return false, fault_at(0, .Bad_Attribute)
						}
						rep = r_u64
					}
					if tok.self_closing {
						ps := &wb.sheets[cur_sheet_idx]
						if len(ps.rows) > 0 || no_header {
							ods_saturate_add_empty_rows(&pending_empty_rows, rep)
						}
					} else {
						in_row = true
						row_depth = xr.depth
						row_rep = rep
						pending_empty_cols = 0
						clear(&row_cells)
					}
				}
				continue
			}

			if !in_cell {
				is_cov := loc == "covered-table-cell"
				if loc == "table-cell" || is_cov {
					ca := ods_read_cell_attrs(xml_attrs(&xr), is_cov, &scratch, &val_attr_buf) or_return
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
						cell_vtype = ca.vtype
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

			// Inside `<table:table-cell>`.
			if !in_p {
				if loc == "p" || loc == "h" {
					if p_count > 0 {
						if text_has_raw {
							append(&text_buf, ..transmute([]u8)text_raw) or_return
							text_raw, text_has_raw = "", false
						}
						append(&text_buf, '\n') or_return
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
				if text_has_raw {
					append(&text_buf, ..transmute([]u8)text_raw) or_return
					text_raw, text_has_raw = "", false
				}
				append(&text_buf, '\t' if loc == "tab" else '\n') or_return
			}

		case .End_Elem:
			if in_p && xr.depth < p_depth {
				in_p = false
			}
			if in_cell && xr.depth < cell_depth {
				in_cell = false
				cell := Cell{kind = .Empty}
				if !cell_is_covered {
					text_val := text_raw if text_has_raw else string(text_buf[:])
					cell = ods_finish_cell(wb, cell_vtype, val_attr_raw, has_val_attr, text_val, p_count > 0, budget) or_return
				}
				ods_append_cell(&row_cells, &pending_empty_cols, cell, cell_rep, node_cell_cap, total_cells, budget) or_return
			}
			if in_row && xr.depth < row_depth {
				in_row = false
				ps := &wb.sheets[cur_sheet_idx]
				ods_flush_row(ps, row_cells[:], row_rep, &pending_empty_rows, no_header, node_cell_cap, mem_limit, &total_cells, budget, steps, step_limit) or_return
			}
			if in_selected_table && xr.depth < table_depth {
				in_selected_table = false
				pending_empty_rows = 0
			}
			if in_spreadsheet && xr.depth < ss_depth {
				in_spreadsheet = false
			}

		case .Text:
			if in_cell && in_p && !cell_is_covered && !has_val_attr {
				text_accum_push(&text_raw, &text_has_raw, &text_buf, tok, mem_limit) or_return
			}
		}
	}
}
