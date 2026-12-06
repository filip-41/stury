package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) parser:
// validates `mimetype` (when present) and parses `content.xml` (`office:spreadsheet` -> `table:table`),
// handling `table:number-rows-repeated` and `table:number-columns-repeated` with O(1) trailing
// empty row/cell trimming and strict expansion-attack guards, typed `office:value-type` cells,
// and multi-paragraph `<text:p>` text assembly.

@(private) ODS_MIMETYPE :: "application/vnd.oasis.opendocument.spreadsheet"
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

	z := zip_open(src, opts.budget, allocator) or_return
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
			loc := xml_local_name(tok.name)
			if !in_spreadsheet && loc == "spreadsheet" && !tok.self_closing {
				in_spreadsheet = true
				ss_depth = len(xr.stack)
			} else if in_spreadsheet && loc == "table" {
				cur_depth := len(xr.stack) + (1 if tok.self_closing else 0)
				if cur_depth == ss_depth + 1 {
					nm := ""
					if a, ok := ods_find_attr(xr.attrs[:], "table:name", "name"); ok {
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
			if in_spreadsheet && len(xr.stack) < ss_depth {
				in_spreadsheet = false
			}
		}
	}
}

@(private = "file")
ods_find_attr :: proc "contextless" (attrs: []Xml_Attr, exact: string, local: string) -> (Xml_Attr, bool) {
	if a, ok := xml_find_attr(attrs, exact); ok {
		return a, true
	}
	return xml_find_attr_local(attrs, local)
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
	vtype_buf := make([dynamic]u8, allocator)
	defer delete(vtype_buf)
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
	cell_depth := 0
	cell_rep := u64(1)
	has_val_attr := false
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
			loc := xml_local_name(tok.name)
			if !in_spreadsheet {
				if loc == "spreadsheet" {
					saw_spreadsheet = true
					if !tok.self_closing {
						in_spreadsheet = true
						ss_depth = len(xr.stack)
					}
				}
				continue
			}

			if !in_selected_table {
				cur_depth := len(xr.stack) + (1 if tok.self_closing else 0)
				if loc == "table" && cur_depth == ss_depth + 1 {
					idx := table_idx
					table_idx += 1
					found_tables^ = table_idx
					want := all_sheets || idx == target_idx
					if want {
						nm := ""
						if a, ok := ods_find_attr(xr.attrs[:], "table:name", "name"); ok {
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
							table_depth = len(xr.stack)
						}
					}
				}
				continue
			}

			if !in_row {
				if loc == "table-row" {
					rep := u64(1)
					if a, ok := ods_find_attr(xr.attrs[:], "table:number-rows-repeated", "number-rows-repeated"); ok {
						rs := xml_attr_value(a, &scratch) or_return
						r_u64, rok := parse_pos_u64(rs)
						if !rok {
							return false, fault_at(0, .Bad_Attribute)
						}
						rep = r_u64
					}
					if tok.self_closing {
						ps := &wb.sheets[cur_sheet_idx]
						if len(ps.rows) > 0 || no_header {
							cap_rows := u64(MAX_SHEET_ROWS) + 1
							add := min(rep, cap_rows)
							if pending_empty_rows > cap_rows - add {
								pending_empty_rows = cap_rows
							} else {
								pending_empty_rows += add
							}
						}
					} else {
						in_row = true
						row_depth = len(xr.stack)
						row_rep = rep
						pending_empty_cols = 0
						clear(&row_cells)
					}
				}
				continue
			}

			if !in_cell {
				if loc == "table-cell" || loc == "covered-table-cell" {
					rep := u64(1)
					if a, ok := ods_find_attr(xr.attrs[:], "table:number-columns-repeated", "number-columns-repeated"); ok {
						cs := xml_attr_value(a, &scratch) or_return
						c_u64, cok := parse_pos_u64(cs)
						if !cok {
							return false, fault_at(0, .Bad_Attribute)
						}
						rep = c_u64
					}

					clear(&vtype_buf)
					clear(&val_attr_buf)
					clear(&text_buf)
					has_val_attr = false
					p_count = 0
					in_p = false

					if loc == "table-cell" {
						if vt, ok := ods_find_attr(xr.attrs[:], "office:value-type", "value-type"); ok {
							vs := xml_attr_value(vt, &scratch) or_return
							append(&vtype_buf, ..transmute([]u8)vs) or_return
						}
						vtype := string(vtype_buf[:])
						exact_name, local_name := "", ""
						switch vtype {
						case "float", "currency", "percentage":
							exact_name, local_name = "office:value", "value"
						case "boolean":
							exact_name, local_name = "office:boolean-value", "boolean-value"
						case "date":
							exact_name, local_name = "office:date-value", "date-value"
						case "time":
							exact_name, local_name = "office:time-value", "time-value"
						case "string":
							exact_name, local_name = "office:string-value", "string-value"
						}
						if local_name != "" {
							if va, ok := ods_find_attr(xr.attrs[:], exact_name, local_name); ok {
								vas := xml_attr_value(va, &scratch) or_return
								append(&val_attr_buf, ..transmute([]u8)vas) or_return
								has_val_attr = true
							}
						}
					}

					if tok.self_closing {
						cell := ods_finish_cell(wb, string(vtype_buf[:]), string(val_attr_buf[:]), has_val_attr, "", false, budget) or_return
						ods_append_cell(&row_cells, &pending_empty_cols, cell, rep, node_cell_cap, total_cells, budget) or_return
					} else {
						in_cell = true
						cell_depth = len(xr.stack)
						cell_rep = rep
					}
				}
				continue
			}

			// Inside `<table:table-cell>`.
			if !in_p {
				if loc == "p" || loc == "h" {
					if p_count > 0 {
						append(&text_buf, '\n') or_return
					}
					p_count += 1
					if !tok.self_closing {
						in_p = true
						p_depth = len(xr.stack)
					}
				}
			} else {
				// Inline whitespace elements inside `<text:p>`.
				if loc == "s" {
					cnt := u64(1)
					if ca, ok := ods_find_attr(xr.attrs[:], "text:c", "c"); ok {
						cs := xml_attr_value(ca, &scratch) or_return
						parsed, cok := parse_pos_u64(cs)
						if !cok {
							return false, fault_at(0, .Bad_Attribute)
						}
						cnt = parsed
					}
					if budget.expansion > 0 && (cnt > budget.expansion || text_expanded > budget.expansion - cnt) {
						return false, tape.Exceeded{at = 0, kind = .Expansion}
					}
					if cnt > MAX_SPACE_REPEAT || u64(len(text_buf)) + cnt > mem_limit {
						return false, tape.Exceeded{at = 0, kind = .Memory}
					}
					text_expanded += cnt
					for _ in 0 ..< int(cnt) {
						append(&text_buf, ' ') or_return
					}
				} else if loc == "tab" {
					append(&text_buf, '\t') or_return
				} else if loc == "line-break" {
					append(&text_buf, '\n') or_return
				}
			}

		case .End_Elem:
			if in_p && len(xr.stack) < p_depth {
				in_p = false
			}
			if in_cell && len(xr.stack) < cell_depth {
				in_cell = false
				cell := ods_finish_cell(wb, string(vtype_buf[:]), string(val_attr_buf[:]), has_val_attr, string(text_buf[:]), p_count > 0, budget) or_return
				ods_append_cell(&row_cells, &pending_empty_cols, cell, cell_rep, node_cell_cap, total_cells, budget) or_return
			}
			if in_row && len(xr.stack) < row_depth {
				in_row = false
				// Trailing `pending_empty_cols` are discarded in O(1).
				trim_n := len(row_cells)
				for trim_n > 0 && row_cells[trim_n - 1].kind == .Empty {
					trim_n -= 1
				}
				ps := &wb.sheets[cur_sheet_idx]
				if trim_n == 0 {
					if len(ps.rows) > 0 || no_header {
						cap_rows := u64(MAX_SHEET_ROWS) + 1
						add := min(row_rep, cap_rows)
						if pending_empty_rows > cap_rows - add {
							pending_empty_rows = cap_rows
						} else {
							pending_empty_rows += add
						}
					}
				} else {
					if pending_empty_rows > 0 {
						if pending_empty_rows > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + pending_empty_rows >= u64(MAX_SHEET_ROWS) {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						eff_cols := u64(1) if no_header else max(u64(ps.max_cols), u64(trim_n), u64(1))
						if total_cells > node_cell_cap || pending_empty_rows > (node_cell_cap - total_cells) / eff_cols {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						if budget.nodes > 0 && (pending_empty_rows > u64(budget.nodes) + 1 || u64(len(ps.rows)) + pending_empty_rows > u64(budget.nodes) + 1) {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						if budget.memory > 0 && pending_empty_rows * size_of(Parsed_Row) > budget.memory {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						if step_limit > 0 {
							bump_steps(steps, step_limit, pending_empty_rows) or_return
						}
						empty_lo := u32(len(ps.cells))
						for _ in 0 ..< int(pending_empty_rows) {
							append(&ps.rows, Parsed_Row{cell_lo = empty_lo, cell_n = 0}) or_return
						}
						total_cells += pending_empty_rows * eff_cols
						pending_empty_rows = 0
					}
					// Guard against huge repeat counts on non-empty rows before materializing.
					if row_rep > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + row_rep > u64(MAX_SHEET_ROWS) {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					if total_cells > node_cell_cap || row_rep > (node_cell_cap - total_cells) / u64(trim_n) {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					if budget.memory > 0 {
						need_bytes := row_rep * (size_of(Parsed_Row) + u64(trim_n) * size_of(Cell))
						if need_bytes > budget.memory {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
					}
					if step_limit > 0 {
						bump_steps(steps, step_limit, row_rep) or_return
					}
					for _ in 0 ..< int(row_rep) {
						cell_lo := u32(len(ps.cells))
						append(&ps.cells, ..row_cells[:trim_n]) or_return
						append(&ps.rows, Parsed_Row{cell_lo = cell_lo, cell_n = u32(trim_n)}) or_return
						total_cells += u64(trim_n)
					}
					if trim_n > ps.max_cols {
						ps.max_cols = trim_n
					}
				}
			}
			if in_selected_table && len(xr.stack) < table_depth {
				in_selected_table = false
				pending_empty_rows = 0
			}
			if in_spreadsheet && len(xr.stack) < ss_depth {
				in_spreadsheet = false
			}

		case .Text:
			if in_cell && in_p {
				if u64(len(text_buf)) + u64(len(tok.text)) > mem_limit {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&text_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}

@(private = "file", require_results)
ods_append_cell :: proc(
	row_cells: ^[dynamic]Cell,
	pending_empty: ^u64,
	cell: Cell,
	rep: u64,
	node_cell_cap: u64,
	total_cells: u64,
	budget: tape.Budget,
) -> tape.Error {
	if cell.kind == .Empty {
		// Saturate pending empty columns so trailing repeats cost O(1) time and 0 memory.
		if pending_empty^ > u64(MAX_SHEET_COLS) + 1 - min(rep, u64(MAX_SHEET_COLS) + 1) {
			pending_empty^ = u64(MAX_SHEET_COLS) + 1
		} else {
			pending_empty^ += rep
		}
		return nil
	}
	// Non-empty cell: verify pending empty gap + repeat count fits within MAX_SHEET_COLS and budgets.
	if pending_empty^ > u64(MAX_SHEET_COLS) || rep > u64(MAX_SHEET_COLS) || u64(len(row_cells)) + pending_empty^ + rep > u64(MAX_SHEET_COLS) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	need_cols := u64(len(row_cells)) + pending_empty^ + rep
	if budget.memory > 0 && need_cols * size_of(Cell) > budget.memory {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if need_cols > node_cell_cap || total_cells > node_cell_cap || need_cols > node_cell_cap - total_cells {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if pending_empty^ > 0 {
		old_n := len(row_cells)
		new_n := old_n + int(pending_empty^)
		resize(row_cells, new_n) or_return
		for k in old_n ..< new_n {
			row_cells[k] = {kind = .Empty}
		}
		pending_empty^ = 0
	}
	for _ in 0 ..< int(rep) {
		append(row_cells, cell) or_return
	}
	return nil
}

@(private = "file", require_results)
ods_finish_cell :: proc(
	wb: ^Parsed_Workbook,
	vtype: string,
	val_attr: string,
	has_val_attr: bool,
	text_val: string,
	has_p: bool,
	budget: tape.Budget,
) -> (cell: Cell, err: tape.Error) {
	switch vtype {
	case "", "void":
		if has_p && len(text_val) > 0 {
			lo, n := wb_intern(wb, text_val, budget) or_return
			return {kind = .String, lo = lo, n = n}, nil
		}
		return {kind = .Empty}, nil

	case "float", "currency", "percentage":
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 {
			return {kind = .Empty}, nil
		}
		c, ok := parse_sheet_number(raw)
		if !ok {
			return {}, fault_at(0, .Bad_Cell)
		}
		return c, nil

	case "boolean":
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 {
			return {kind = .Empty}, nil
		}
		if raw == "true" || raw == "TRUE" || raw == "1" {
			return {kind = .Bool, b = true}, nil
		}
		if raw == "false" || raw == "FALSE" || raw == "0" {
			return {kind = .Bool, b = false}, nil
		}
		return {}, fault_at(0, .Bad_Cell)

	case "date", "time":
		raw := val_attr if has_val_attr else text_val
		if len(raw) == 0 && !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, raw, budget) or_return
		return {kind = .String, lo = lo, n = n}, nil

	case "string":
		raw := val_attr if has_val_attr else text_val
		if !has_val_attr && !has_p {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, raw, budget) or_return
		return {kind = .String, lo = lo, n = n}, nil
	}
	return {}, fault_at(0, .Bad_Cell)
}

@(private = "file")
parse_pos_u64 :: proc "contextless" (s: string) -> (val: u64, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc := u64(0)
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if acc > (max(u64) - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	if acc == 0 {
		return 0, false
	}
	return acc, true
}
