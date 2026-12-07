package sheet

import "base:runtime"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) worksheet XML parser (`<worksheet><sheetData><row><c>...`).

@(private = "file")
Xlsx_Cell_Type :: enum u8 {
	Number,     // "" or "n"
	Shared,     // "s"
	Inline_Str, // "inlineStr"
	Str,        // "str"
	Err,        // "e"
	Date,       // "d"
	Bool,       // "b"
}

@(private = "file")
xlsx_parse_cell_type :: #force_inline proc "contextless" (t: string) -> (kind: Xlsx_Cell_Type, ok: bool) {
	switch t {
	case "", "n":      return .Number, true
	case "s":          return .Shared, true
	case "inlineStr":  return .Inline_Str, true
	case "str":        return .Str, true
	case "e":          return .Err, true
	case "d":          return .Date, true
	case "b":          return .Bool, true
	}
	return .Number, false
}

@(private = "file")
text_accum_str :: #force_inline proc "contextless" (raw: string, has_raw: bool, buf: []u8) -> string {
	return raw if has_raw else string(buf)
}

@(private, require_results)
xlsx_parse_worksheet :: proc(
	xml_bytes: []u8,
	ss: ^Shared_Strings,
	styles: ^Xlsx_Styles,
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	no_header: bool,
	budget: tape.Budget,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	total_cells: ^u64,
	allocator: runtime.Allocator,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	v_buf := make([dynamic]u8, allocator)
	defer delete(v_buf)
	is_buf := make([dynamic]u8, allocator)
	defer delete(is_buf)
	row_cells := make([dynamic]Cell, allocator)
	defer delete(row_cells)

	node_cell_cap := DEFAULT_MAX_CELLS
	if budget.nodes > 0 {
		node_cell_cap = min(node_cell_cap, u64(budget.nodes))
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE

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
	v_raw := ""
	v_has_raw := false
	is_raw := ""
	is_has_raw := false
	pending_empty_rows := u64(0)

	cell_col := 0
	next_col := 0
	cell_type := Xlsx_Cell_Type.Number
	cell_style := -1

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_worksheet {
				return false, fault_at(0, .Bad_Workbook)
			}
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !saw_worksheet {
				if xr.depth <= 1 {
					if loc != "worksheet" {
						return false, fault_at(0, .Bad_Workbook)
					}
					saw_worksheet = true
				}
				continue
			}
			if !in_sheet_data {
				if loc == "sheetData" && !tok.self_closing && xr.depth == 2 {
					in_sheet_data = true
					sheet_data_depth = xr.depth
					pending_empty_rows = 0
				}
				continue
			}
			if !in_row {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "row" && cur_depth == sheet_data_depth + 1 {
					if tok.self_closing {
						if len(ps.rows) > 0 || no_header {
							pending_empty_rows += 1
						}
					} else {
						in_row = true
						row_depth = xr.depth
						clear(&row_cells)
						next_col = 0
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
							parsed_col, rok := parse_col_ref(rs)
							if !rok {
								return false, fault_at(0, .Bad_Cell)
							}
							col = parsed_col
							has_r = true
						} else if a.name == "t" {
							ts := xml_attr_value(a, &scratch) or_return
							parsed_t, tok_ok := xlsx_parse_cell_type(ts)
							if !tok_ok {
								return false, fault_at(0, .Bad_Cell)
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
						return false, tape.Exceeded{at = 0, kind = .Memory}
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

			// Inside `<c>` (match only direct `<v>`, `<is>`, and valid `<is>` children).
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
					if in_is_t && xr.depth < is_t_depth {
						in_is_t = false
					}
					if in_is_r && xr.depth < is_r_depth {
						in_is_r = false
					}
					if is_phonetic > 0 && xml_tok_local(tok) == "rPh" {
						is_phonetic -= 1
					}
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
					v_text := text_accum_str(v_raw, v_has_raw, v_buf[:])
					is_text := text_accum_str(is_raw, is_has_raw, is_buf[:])
					cell := xlsx_finish_cell(wb, ss, styles, cell_type, cell_style, v_text, is_text, saw_v, saw_is, budget) or_return
					if cell.kind != .Empty {
						if cell_col >= MAX_SHEET_COLS {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						need_cols := u64(cell_col + 1)
						if budget.memory > 0 && need_cols * size_of(Cell) > budget.memory {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						if need_cols > node_cell_cap || total_cells^ > node_cell_cap || need_cols > node_cell_cap - total_cells^ {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						if cell_col >= len(row_cells) {
							old_n := len(row_cells)
							resize(&row_cells, cell_col + 1) or_return
							for k in old_n ..< cell_col {
								row_cells[k] = {kind = .Empty}
							}
						}
						row_cells[cell_col] = cell
					}
				}
			} else if in_row && xr.depth < row_depth {
				in_row = false
				trim_n := len(row_cells)
				for trim_n > 0 && row_cells[trim_n - 1].kind == .Empty {
					trim_n -= 1
				}
				if trim_n == 0 {
					if len(ps.rows) > 0 || no_header {
						pending_empty_rows += 1
					}
				} else {
					flush_pending_empty_rows(ps, &pending_empty_rows, trim_n, no_header, node_cell_cap, total_cells, budget, steps, step_limit) or_return
					if len(ps.rows) >= MAX_SHEET_ROWS {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					if u64(trim_n) > node_cell_cap || total_cells^ > node_cell_cap || u64(trim_n) > node_cell_cap - total_cells^ {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					cell_lo := u32(len(ps.cells))
					append(&ps.cells, ..row_cells[:trim_n]) or_return
					append(&ps.rows, Parsed_Row{cell_lo = cell_lo, cell_n = u32(trim_n)}) or_return
					if trim_n > ps.max_cols {
						ps.max_cols = trim_n
					}
					total_cells^ += u64(trim_n)
				}
			} else if in_sheet_data && xr.depth < sheet_data_depth {
				in_sheet_data = false
				pending_empty_rows = 0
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
xlsx_finish_cell :: proc(
	wb: ^Parsed_Workbook,
	ss: ^Shared_Strings,
	styles: ^Xlsx_Styles,
	cell_type: Xlsx_Cell_Type,
	cell_style: int,
	v_text: string,
	is_text: string,
	saw_v: bool,
	saw_is: bool,
	budget: tape.Budget,
) -> (cell: Cell, err: tape.Error) {
	switch cell_type {
	case .Number:
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		c, ok := parse_sheet_number(v_text)
		if !ok {
			return {}, fault_at(0, .Bad_Cell)
		}
		if styles != nil && cell_style >= 0 && cell_style < len(styles.xf_kinds) {
			dk := styles.xf_kinds[cell_style]
			if dk != .None {
				serial := f64(c.val.i) if c.kind == .Int else c.val.f
				dbuf: [64]u8
				if iso, dok := xlsx_format_serial_date(serial, dk, styles.date_1904, &dbuf); dok {
					lo, n := wb_intern(wb, iso, budget) or_return
					return cell_str(lo, n), nil
				}
			}
		}
		return c, nil

	case .Shared:
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		if !ss.present {
			return {}, fault_at(0, .Bad_Shared_String)
		}
		idx_u64, ok := parse_uint_range(v_text, 0, u64(max(int)))
		if !ok || int(idx_u64) >= len(ss.spans) {
			return {}, fault_at(0, .Bad_Shared_String)
		}
		sp := ss.spans[int(idx_u64)]
		s := string(ss.bytes[sp.lo:][:sp.n])
		lo, n := wb_intern(wb, s, budget) or_return
		return cell_str(lo, n), nil

	case .Inline_Str:
		if !saw_is {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, is_text, budget) or_return
		return cell_str(lo, n), nil

	case .Str, .Err, .Date:
		if !saw_v {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, v_text, budget) or_return
		return cell_str(lo, n), nil

	case .Bool:
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		if v_text == "1" || v_text == "true" || v_text == "TRUE" {
			return cell_bool(true), nil
		}
		if v_text == "0" || v_text == "false" || v_text == "FALSE" {
			return cell_bool(false), nil
		}
		return {}, fault_at(0, .Bad_Cell)
	}
	return {}, fault_at(0, .Bad_Cell)
}
