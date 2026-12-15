package sheet

import "base:runtime"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) worksheet XML parser (`<worksheet><sheetData><row><c>...`).

@(private)
Xlsx_Cell_Type :: enum u8 {
	Number,     // "" or "n"
	Shared,     // "s"
	Inline_Str, // "inlineStr"
	Str,        // "str"
	Err,        // "e"
	Date,       // "d"
	Bool,       // "b"
}

@(private)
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

@(private)
text_accum_str :: #force_inline proc "contextless" (raw: string, has_raw: bool, buf: []u8) -> string {
	return raw if has_raw else string(buf)
}

@(private)
Xlsx_Shared_Master :: struct {
	col:  int,
	row:  u32,
	text: string,
}

// OOXML boolean attribute spellings (`ST_Boolean`).
@(private)
xml_bool_true :: #force_inline proc "contextless" (v: string) -> bool {
	return v == "1" || v == "true" || v == "TRUE" || v == "on" || v == "ON"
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
	f_buf := make([dynamic]u8, allocator)
	defer delete(f_buf)
	f_trans_buf := make([dynamic]u8, allocator)
	defer delete(f_trans_buf)
	f_ref_buf := make([dynamic]u8, allocator)
	defer delete(f_ref_buf)
	row_cells := make([dynamic]Cell, allocator)
	defer delete(row_cells)

	shared_masters := make(map[u32]Xlsx_Shared_Master, 0, allocator)
	defer {
		for _, sm in shared_masters {
			delete(sm.text, allocator)
		}
		delete(shared_masters)
	}

	node_cell_cap := DEFAULT_MAX_CELLS
	if budget.nodes > 0 {
		node_cell_cap = min(node_cell_cap, u64(budget.nodes))
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE

	has_row_bounds := ps.row_lo_bound > 0 || ps.row_hi_bound > 0
	has_col_bounds := ps.col_offset > 0 || ps.col_limit > 0
	col_lo_i := int(ps.col_offset)
	col_hi_i := col_lo_i + int(ps.col_limit) - 1 if ps.col_limit > 0 else MAX_SHEET_COLS - 1

	saw_worksheet := false
	in_sheet_data := false
	sheet_data_depth := 0
	in_row := false
	row_depth := 0
	in_cell := false
	cell_depth := 0
	in_v := false
	v_depth := 0
	in_f := false
	f_depth := 0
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
	f_is_shared := false
	f_is_array := false
	f_has_ref := false
	f_has_si := false
	f_si := u32(0)
	v_raw := ""
	v_has_raw := false
	is_raw := ""
	is_has_raw := false
	f_raw := ""
	f_has_raw := false
	pending_blanks := pending_blanks_make(allocator)
	defer pending_blanks_destroy(&pending_blanks)
	next_row_num := u64(1)
	last_row_num := u64(0)
	have_last_row := false
	cur_row_num := u64(0)
	cur_has_r := false
	cur_hidden := false
	cols_sorted := false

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
				if loc == "sheetData" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					if !cols_sorted {
						// Hidden column ranges arrive in document order; sort + dedupe for the compaction walk.
						base_sort.ordered(ps.hidden_cols[:])
						w := 0
						for r_i in 0 ..< len(ps.hidden_cols) {
							if w == 0 || ps.hidden_cols[w - 1] != ps.hidden_cols[r_i] {
								ps.hidden_cols[w] = ps.hidden_cols[r_i]
								w += 1
							}
						}
						resize(&ps.hidden_cols, w) or_return
						cols_sorted = true
					}
					if !tok.self_closing {
						in_sheet_data = true
						sheet_data_depth = xr.depth
						pending_blanks_clear(&pending_blanks)
						next_row_num = 1
						last_row_num = 0
						have_last_row = false
					}
				} else if loc == "col" && xr.depth <= 3 {
					// `<cols><col min=".." max=".." hidden="1"/>`: record hidden 0-based column indices.
					// Invalid min/max tolerates by skipping this `<col>` (as inspect does) instead
					// of failing the whole read: files in the wild carry such entries unread.
					cmin, cmax := u64(0), u64(0)
					chidden := false
					col_ok := true
					for a in xml_attrs(&xr) {
						if a.name == "min" || a.name == "max" {
							av := xml_attr_value(a, &scratch) or_return
							parsed, pok := parse_uint_range(av, 1, u64(MAX_SHEET_COLS))
							if !pok {
								col_ok = false
								continue
							}
							if a.name == "min" {
								cmin = parsed
							} else {
								cmax = parsed
							}
						} else if a.name == "hidden" {
							hv := xml_attr_value(a, &scratch) or_return
							chidden = xml_bool_true(hv)
						}
					}
					if !col_ok {
						chidden = false
					}
					if chidden && cmin >= 1 && cmax >= cmin {
						lo_c := cmin - 1
						hi_c := cmax - 1
						if has_col_bounds {
							if hi_c < u64(col_lo_i) || lo_c > u64(col_hi_i) {
								continue
							}
							lo_c = max(lo_c, u64(col_lo_i))
							hi_c = min(hi_c, u64(col_hi_i))
						}
						if u64(len(ps.hidden_cols)) + (hi_c - lo_c + 1) > u64(MAX_SHEET_COLS) {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						for cidx in lo_c ..= hi_c {
							append(&ps.hidden_cols, u32(cidx) - ps.col_offset) or_return
						}
					}
				} else if loc == "mergeCell" {
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						_, has_sh, mclo, mchi, mrlo, mrhi, mok := parse_a1_range(rv)
						if mok && !has_sh {
							in_bounds := true
							if has_row_bounds && (mrhi < ps.row_lo_bound || (ps.row_hi_bound > 0 && mrlo > ps.row_hi_bound)) {
								in_bounds = false
							}
							if has_col_bounds && (mchi < col_lo_i || mclo > col_hi_i) {
								in_bounds = false
							}
							if in_bounds {
								wb.has_merges = true
								rlo, rn := wb_intern(wb, rv, budget) or_return
								append(&ps.merges, Parsed_Merge{
									row_lo = mrlo,
									row_hi = mrhi,
									col_lo = u32(mclo),
									col_hi = u32(mchi),
									ref_lo = rlo,
									ref_n  = rn,
								}) or_return
							}
						} else {
							wb.has_merges = true
						}
					} else {
						wb.has_merges = true
					}
				} else if loc == "hyperlink" {
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						_, has_sh, hclo, hchi, hrlo, hrhi, hok := parse_a1_range(rv)
						if hok && !has_sh {
							in_bounds := true
							if has_row_bounds && (hrhi < ps.row_lo_bound || (ps.row_hi_bound > 0 && hrlo > ps.row_hi_bound)) {
								in_bounds = false
							}
							if has_col_bounds && (hchi < col_lo_i || hclo > col_hi_i) {
								in_bounds = false
							}
							if in_bounds {
								rel_lo, rel_n := u32(0), u32(0)
								loc_lo, loc_n := u32(0), u32(0)
								for a in xml_attrs(&xr) {
									if a.name == "r:id" || a.name == "id" {
										idv := xml_attr_value(a, &scratch) or_return
										if len(idv) > 0 {
											rel_lo, rel_n = wb_intern(wb, idv, budget) or_return
										}
									} else if a.name == "location" {
										lv := xml_attr_value(a, &scratch) or_return
										if len(lv) > 0 {
											loc_lo, loc_n = wb_intern(wb, lv, budget) or_return
										}
									}
								}
								if rel_n > 0 || loc_n > 0 {
									append(&ps.raw_hyperlinks, Raw_Hyperlink{
										row_lo = hrlo,
										row_hi = hrhi,
										col_lo = u32(hclo),
										col_hi = u32(hchi),
										rel_lo = rel_lo,
										rel_n  = rel_n,
										loc_lo = loc_lo,
										loc_n  = loc_n,
									}) or_return
								}
							}
						}
					}
				} else if loc == "autoFilter" && (xr.depth + (1 if tok.self_closing else 0)) == 2 {
					wb.has_autofilter = true
				} else if loc == "tablePart" && (xr.depth + (1 if tok.self_closing else 0)) == 3 {
					wb.has_tables = true
				}
				continue
			}
			if !in_row {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if loc == "row" && cur_depth == sheet_data_depth + 1 {
					row_num := next_row_num
					row_has_r := false
					row_hidden := false
					for a in xml_attrs(&xr) {
						if a.name == "r" {
							rs := xml_attr_value(a, &scratch) or_return
							if rv, rok := parse_uint_range(rs, 1, max(u64)); rok {
								row_num = rv
								row_has_r = true
							}
						} else if a.name == "hidden" {
							hv := xml_attr_value(a, &scratch) or_return
							row_hidden = xml_bool_true(hv)
						}
					}
					if have_last_row && row_num <= last_row_num {
						return false, fault_at(0, .Bad_Workbook)
					}
					next_row_num = row_num + 1 if row_num < max(u64) else max(u64)
					if tok.self_closing {
						last_row_num = row_num
						have_last_row = true
						row_in_range := !has_row_bounds || (row_num >= u64(ps.row_lo_bound) && (ps.row_hi_bound == 0 || row_num <= u64(ps.row_hi_bound)))
						if row_in_range {
							if len(ps.rows) > 0 || no_header {
								pending_blanks_push(&pending_blanks, u64(len(ps.rows)), row_num, 1, row_hidden, ps.max_cols, no_header, node_cell_cap, total_cells^, budget) or_return
							} else if row_hidden {
								wb.has_hidden_blanks = true
							}
						}
					} else {
						in_row = true
						row_depth = xr.depth
						cur_row_num = row_num
						cur_has_r = row_has_r
						cur_hidden = row_hidden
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
							parsed_col, parsed_row, rok := parse_cell_ref(rs)
							if !rok {
								return false, fault_at(0, .Bad_Cell)
							}
							col = parsed_col
							if !cur_has_r {
								if have_last_row && parsed_row <= last_row_num {
									return false, fault_at(0, .Bad_Workbook)
								}
								if parsed_row > cur_row_num {
									cur_row_num = parsed_row
									next_row_num = parsed_row + 1 if parsed_row < max(u64) else max(u64)
								}
								cur_has_r = true
							}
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
					clear(&f_buf)
					v_raw, v_has_raw = "", false
					is_raw, is_has_raw = "", false
					f_raw, f_has_raw = "", false
					saw_v = false
					saw_is = false
					saw_f = false
					f_is_shared = false
					f_is_array = false
					f_has_ref = false
					f_has_si = false
					f_si = 0
					clear(&f_ref_buf)
					in_v = false
					in_f = false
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

			// Inside `<c>` (match only direct `<f>`, `<v>`, `<is>`, and valid `<is>` children).
			cur_depth := xr.depth + (1 if tok.self_closing else 0)
			if cur_depth == cell_depth + 1 {
				if loc == "f" {
					saw_f = true
					f_is_shared = false
					f_is_array = false
					f_has_ref = false
					f_has_si = false
					f_si = 0
					clear(&f_ref_buf)
					for a in xml_attrs(&xr) {
						if a.name == "t" {
							tv := xml_attr_value(a, &scratch) or_return
							if tv == "shared" {
								f_is_shared = true
							} else if tv == "array" {
								f_is_array = true
							}
						} else if a.name == "ref" {
							rv := xml_attr_value(a, &scratch) or_return
							f_has_ref = true
							clear(&f_ref_buf)
							append(&f_ref_buf, ..transmute([]u8)rv) or_return
						} else if a.name == "si" {
							sv := xml_attr_value(a, &scratch) or_return
							if si_v, sok := parse_uint_range(sv, 0, u64(max(u32))); sok {
								f_has_si = true
								f_si = u32(si_v)
							}
						}
					}
					if !tok.self_closing {
						in_f = true
						f_depth = xr.depth
					}
				} else if loc == "v" {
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
				if in_f && xr.depth < f_depth {
					in_f = false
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
					in_f = false
					in_is = false
					in_is_r = false
					in_is_t = false
					is_phonetic = 0

					row_in_range := !has_row_bounds || (cur_row_num >= u64(ps.row_lo_bound) && (ps.row_hi_bound == 0 || cur_row_num <= u64(ps.row_hi_bound)))
					col_in_range := !has_col_bounds || (cell_col >= col_lo_i && cell_col <= col_hi_i)

					// Record shared-formula masters even when outside slice bounds so in-range slaves translate accurately.
					if saw_f {
						f_text := text_accum_str(f_raw, f_has_raw, f_buf[:])
						is_master := f_is_shared && f_has_ref && f_has_si
						is_slave := f_is_shared && !f_has_ref && f_has_si && len(f_text) == 0
						if is_master && len(f_text) > 0 && cur_row_num <= u64(MAX_SHEET_ROWS) {
							if prev, exists := shared_masters[f_si]; exists {
								delete(prev.text, allocator)
							}
							fc := strings.clone(f_text, allocator) or_return
							if rerr := reserve(&shared_masters, len(shared_masters) + 1); rerr != nil {
								delete(fc, allocator)
								return false, rerr
							}
							shared_masters[f_si] = Xlsx_Shared_Master{col = cell_col, row = u32(cur_row_num), text = fc}
						}
						if row_in_range && col_in_range && cur_row_num <= u64(MAX_SHEET_ROWS) {
							wb.has_formulas = true
							clear(&f_trans_buf)
							resolved_f := f_text
							if is_slave {
								if sm, ok_sm := shared_masters[f_si]; ok_sm {
									translate_shared_formula(sm.text, cell_col - sm.col, int(cur_row_num) - int(sm.row), &f_trans_buf) or_return
									resolved_f = string(f_trans_buf[:])
								}
							}
							// Emit Excel formula-bar spelling (`"=" + raw_formula`) when non-empty.
							flo, fn := u32(0), u32(0)
							if len(resolved_f) > 0 {
								if resolved_f[0] == '=' {
									flo, fn = wb_intern(wb, resolved_f, budget) or_return
								} else {
									clear(&scratch)
									append(&scratch, '=') or_return
									append(&scratch, ..transmute([]u8)resolved_f) or_return
									flo, fn = wb_intern(wb, string(scratch[:]), budget) or_return
								}
							}
							append(&ps.formulas, Parsed_Formula{
								row_num          = u32(cur_row_num),
								col              = u32(cell_col),
								text_lo          = flo,
								text_n           = fn,
								is_shared_master = is_master,
								is_shared_slave  = is_slave,
								is_array_master  = f_is_array && f_has_ref,
							}) or_return
						}
						// Multi-cell CSE/array formula (`<f t="array" ref="C2:C10">`): record every
						// in-bounds slave cell in `ps.formulas` so edits cannot overwrite array slaves silently.
						if f_is_array && f_has_ref && len(f_ref_buf) > 0 {
							_, has_sh, aclo, achi, arlo, arhi, aok := parse_a1_range(string(f_ref_buf[:]))
							if aok && !has_sh && (arlo != arhi || aclo != achi) {
								r_lo := max(arlo, ps.row_lo_bound if ps.row_lo_bound > 0 else u32(1))
								r_hi := min(arhi, ps.row_hi_bound if ps.row_hi_bound > 0 else u32(MAX_SHEET_ROWS))
								c_lo := max(aclo, col_lo_i if has_col_bounds else 0)
								c_hi := min(achi, col_hi_i if has_col_bounds else MAX_SHEET_COLS - 1)
								if r_lo <= r_hi && c_lo <= c_hi {
									area := u64(r_hi - r_lo + 1) * u64(c_hi - c_lo + 1)
									if area > node_cell_cap || area > mem_limit / size_of(Parsed_Formula) {
										return false, tape.Exceeded{at = 0, kind = .Memory}
									}
									wb.has_formulas = true
									aflo, afn := u32(0), u32(0)
									if len(f_text) > 0 {
										if f_text[0] == '=' {
											aflo, afn = wb_intern(wb, f_text, budget) or_return
										} else {
											clear(&scratch)
											append(&scratch, '=') or_return
											append(&scratch, ..transmute([]u8)f_text) or_return
											aflo, afn = wb_intern(wb, string(scratch[:]), budget) or_return
										}
									}
									for rr in r_lo ..= r_hi {
										for cc in c_lo ..= c_hi {
											if u64(rr) == cur_row_num && cc == cell_col {
												continue
											}
											append(&ps.formulas, Parsed_Formula{
												row_num        = rr,
												col            = u32(cc),
												text_lo        = aflo,
												text_n         = afn,
												is_array_slave = true,
											}) or_return
										}
									}
								}
							}
						}
					}

					if !row_in_range || !col_in_range {
						continue
					}

					v_text := text_accum_str(v_raw, v_has_raw, v_buf[:])
					is_text := text_accum_str(is_raw, is_has_raw, is_buf[:])
					cell := xlsx_finish_cell(wb, ss, styles, cell_type, cell_style, v_text, is_text, saw_v, saw_is, budget) or_return
					if saw_f && cell.kind == .Empty {
						wb.has_missing_cached_formulas = true
						if len(ps.formulas) > 0 && ps.formulas[len(ps.formulas) - 1].row_num == u32(cur_row_num) && ps.formulas[len(ps.formulas) - 1].col == u32(cell_col) {
							ps.formulas[len(ps.formulas) - 1].missing_value = true
						}
					}
					if cell.kind != .Empty {
						log_col := cell_col - col_lo_i
						if log_col < 0 || log_col >= MAX_SHEET_COLS {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						need_cols := u64(log_col + 1)
						if budget.memory > 0 && need_cols * size_of(Cell) > budget.memory {
							return false, tape.Exceeded{at = 0, kind = .Memory}
						}
						if need_cols > node_cell_cap || total_cells^ > node_cell_cap || need_cols > node_cell_cap - total_cells^ {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						if log_col >= len(row_cells) {
							old_n := len(row_cells)
							resize(&row_cells, log_col + 1) or_return
							for k in old_n ..< log_col {
								row_cells[k] = {kind = .Empty}
							}
						}
						row_cells[log_col] = cell
					}
				}
			} else if in_row && xr.depth < row_depth {
				in_row = false
				if have_last_row && cur_row_num <= last_row_num {
					return false, fault_at(0, .Bad_Workbook)
				}
				last_row_num = cur_row_num
				have_last_row = true
				row_in_range := !has_row_bounds || (cur_row_num >= u64(ps.row_lo_bound) && (ps.row_hi_bound == 0 || cur_row_num <= u64(ps.row_hi_bound)))
				if !row_in_range {
					continue
				}
				trim_n := len(row_cells)
				for trim_n > 0 && row_cells[trim_n - 1].kind == .Empty {
					trim_n -= 1
				}
				if trim_n == 0 {
					if len(ps.rows) > 0 || no_header {
						pending_blanks_push(&pending_blanks, u64(len(ps.rows)), cur_row_num, 1, cur_hidden, ps.max_cols, no_header, node_cell_cap, total_cells^, budget) or_return
					} else if cur_hidden {
						wb.has_hidden_blanks = true
					}
				} else {
					flush_pending_blank_runs(ps, &pending_blanks, trim_n, no_header, node_cell_cap, total_cells, budget, steps, step_limit) or_return
					if len(ps.rows) >= MAX_SHEET_ROWS || cur_row_num < 1 || cur_row_num > u64(MAX_SHEET_ROWS) {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					if u64(trim_n) > node_cell_cap || total_cells^ > node_cell_cap || u64(trim_n) > node_cell_cap - total_cells^ {
						return false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					cell_lo := u32(len(ps.cells))
					append(&ps.cells, ..row_cells[:trim_n]) or_return
					append(&ps.rows, Parsed_Row{cell_lo = cell_lo, cell_n = u32(trim_n), row_num = u32(cur_row_num), hidden = cur_hidden}) or_return
					if cur_hidden {
						ps.has_hidden_rows = true
					}
					if trim_n > ps.max_cols {
						ps.max_cols = trim_n
					}
					total_cells^ += u64(trim_n)
				}
			} else if in_sheet_data && xr.depth < sheet_data_depth {
				in_sheet_data = false
				if pending_blanks.any_hidden {
					wb.has_hidden_blanks = true // trailing hidden blanks are dropped, but seen
				}
				pending_blanks_clear(&pending_blanks)
			}

		case .Text:
			if in_cell {
				if in_v {
					text_accum_push(&v_raw, &v_has_raw, &v_buf, tok, mem_limit) or_return
				} else if in_f {
					text_accum_push(&f_raw, &f_has_raw, &f_buf, tok, mem_limit) or_return
				} else if in_is && in_is_t && is_phonetic == 0 {
					text_accum_push(&is_raw, &is_has_raw, &is_buf, tok, mem_limit) or_return
				}
			}
		}
	}
}

@(private, require_results)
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
	// Style accounting for every cell type (strings/bools/dates included, not just numbers):
	// a parsed xf with a non-default, non-date component is dropped by value-only writes.
	// Without a usable styles table, any explicit style index counts.
	if cell_style >= 0 {
		if styles != nil && cell_style < len(styles.xf_styled) {
			if styles.xf_styled[cell_style] {
				wb.has_styles = true
			}
		} else if cell_style > 0 {
			wb.has_styles = true
		}
	}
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
				if iso, tdk, dok := xlsx_format_serial_date(serial, dk, styles.date_1904, &dbuf); dok {
					lo, n := wb_intern(wb, iso, budget) or_return
					if tdk != .None {
						wb.has_dates = true
						return cell_date_str(lo, n, tdk), nil
					}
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

	case .Date:
		// `t="d"` cells carry an ISO-8601 date/time in `<v>`; tag it native when it parses as one.
		if !saw_v {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, v_text, budget) or_return
		if dk := iso_date_kind_of(v_text); dk != .None {
			wb.has_dates = true
			return cell_date_str(lo, n, dk), nil
		}
		return cell_str(lo, n), nil

	case .Str, .Err:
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
