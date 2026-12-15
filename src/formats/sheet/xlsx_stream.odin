package sheet

import "base:runtime"
import "core:bytes"
import "core:strings"
import "stury:lib/core/tape"

// True streaming row-by-row `.xlsx` reader for single-sheet `Records` (`records_scan`).
// Keeps O(1) rows in memory instead of materializing an entire `Parsed_Workbook`, and stops
// parsing worksheet XML as soon as the caller stops pulling rows (e.g. `limit(10; .)` or SQL `LIMIT`).

@(private = "file")
Stream_Owned_Formula :: struct {
	col:  u32,
	text: string,
}

@(private = "file")
Stream_Blank_Row :: struct {
	row_num:  u64,
	hidden:   bool,
	formulas: []Stream_Owned_Formula,
}

@(private = "file")
Stream_Array_Formula :: struct {
	row_lo:  u32,
	row_hi:  u32,
	col_lo:  int,
	col_hi:  int,
	text:    string,
}

@(private)
Xlsx_Stream :: struct {
	allocator:        runtime.Allocator,
	wb:               Parsed_Workbook,
	ss:               Shared_Strings,
	styles:           Xlsx_Styles,
	ws_buf:           [dynamic]u8,
	xr:               Xml_Reader,
	xr_inited:        bool,
	sheet_name:       string,
	col_offset:       u32,
	col_limit:        u32,
	row_lo_bound:     u32,
	row_hi_bound:     u32,
	no_header:        bool,
	skip_hidden_rows: bool,
	header_row:       u16,

	width:            int,
	virtual_headers:  bool,
	hdr_cells:        [dynamic]Cell,
	hdr_str_mark:     int,
	hdr_slab_bytes:   u64,

	shared_masters:   map[u32]Xlsx_Shared_Master,
	active_arrays:    [dynamic]Stream_Array_Formula,
	row_cells:        [dynamic]Cell,
	row_formulas:     [dynamic]Parsed_Formula,
	pending_blanks:   [dynamic]Stream_Blank_Row,
	blank_emit_idx:   int,
	has_deferred_row: bool,
	deferred_row_num: u32,
	deferred_hidden:  bool,

	scratch:          [dynamic]u8,
	v_buf:            [dynamic]u8,
	is_buf:           [dynamic]u8,
	f_buf:            [dynamic]u8,
	f_trans_buf:      [dynamic]u8,
	f_ref_buf:        [dynamic]u8,

	wb_flags:         tape.Doc_Flags,
	in_sheet_data:    bool,
	sheet_data_depth: int,
	next_row_num:     u64,
	last_row_num:     u64,
	have_last_row:    bool,
	saw_any_row:      bool,
	eof:              bool,

	steps:            u64,
	step_limit:       u64,
	budget:           tape.Budget,
	mem_limit:        u64,
}

@(private = "file")
stream_clear_pending_blanks :: proc(s: ^Xlsx_Stream) {
	a := s.allocator
	for b in s.pending_blanks {
		for bf in b.formulas { delete(bf.text, a) }
		delete(b.formulas, a)
	}
	clear(&s.pending_blanks)
	s.blank_emit_idx = 0
}

@(private = "file")
stream_header_name :: #force_inline proc "contextless" (s: ^Xlsx_Stream, ci: int, scratch: []u8) -> string {
	if s.virtual_headers || ci >= len(s.hdr_cells) {
		return col_index_to_letters(ci, scratch)
	}
	return cell_header_text(&s.wb, s.hdr_cells[ci], ci, scratch)
}

@(private)
xlsx_stream_destroy :: proc(s: ^Xlsx_Stream) {
	if s == nil {
		return
	}
	a := s.allocator
	if s.xr_inited {
		xml_reader_destroy(&s.xr)
	}
	delete(s.ws_buf)
	delete(s.sheet_name, a)
	delete(s.hdr_cells)
	for _, sm in s.shared_masters {
		delete(sm.text, a)
	}
	delete(s.shared_masters)
	for af in s.active_arrays {
		delete(af.text, a)
	}
	delete(s.active_arrays)
	delete(s.row_cells)
	delete(s.row_formulas)
	stream_clear_pending_blanks(s)
	delete(s.pending_blanks)
	delete(s.scratch)
	delete(s.v_buf)
	delete(s.is_buf)
	delete(s.f_buf)
	delete(s.f_trans_buf)
	delete(s.f_ref_buf)
	xlsx_styles_destroy(&s.styles)
	shared_strings_destroy(&s.ss)
	workbook_destroy(&s.wb)
	free(s, a)
}

// Attempts to open a streaming single-sheet `.xlsx` reader. Returns `opened = false, err = nil`
// when the input or options require the full `parse_workbook` path (e.g. comments, merges,
// hyperlinks, `--all-sheets`, `--fill-merged`, `--skip-hidden-cols`, or explicit budgets).
@(private, require_results)
xlsx_stream_try_open :: proc(
	src: []u8,
	opts: Options,
	allocator: runtime.Allocator,
) -> (s: ^Xlsx_Stream, opened: bool, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	if sopts.all_sheets ||
	   (.Fill_Merged in sopts.flags) ||
	   (.Skip_Hidden_Cols in sopts.flags) ||
	   opts.dups == .Refuse ||
	   opts.budget.memory > 0 || opts.budget.nodes > 0 || opts.budget.steps > 0 {
		return nil, false, nil
	}

	ctx := xlsx_open_ctx(src, opts, allocator) or_return
	defer xlsx_open_ctx_destroy(&ctx)

	if len(ctx.selected) != 1 {
		return nil, false, nil
	}
	sel := ctx.selected[0]
	if len(sel.table_target) > 0 && sel.table_header_rows == 0 {
		return nil, false, nil
	}
	ref := ctx.refs[sel.sheet_idx]

	// Fall back to full parse when the worksheet has comments or external hyperlink rels.
	srels_path := xlsx_rels_path_for(ref.target, allocator) or_return
	defer delete(srels_path, allocator)
	if srels_entry, has_srels := zip_find(&ctx.z, srels_path); has_srels {
		srels_bytes := zip_extract(&ctx.z, srels_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return
		srels := make([dynamic]Xlsx_Sheet_Rel, allocator)
		defer {
			for sr in srels {
				delete(sr.id, allocator)
				delete(sr.target, allocator)
			}
			delete(srels)
		}
		sr_tol := xlsx_parse_sheet_rels_xml(srels_bytes, xlsx_dir_of(ref.target), &srels, ctx.max_depth, ctx.lax_utf8, &ctx.steps, ctx.step_limit, allocator) or_return
		if sr_tol { ctx.tolerated = true }
		for sr in srels {
			#partial switch sr.kind {
			case .Comments, .Threaded_Comments, .Hyperlink:
				return nil, false, nil
			}
		}
	}

	ws_entry, has_ws := zip_find(&ctx.z, ref.target)
	if !has_ws {
		return nil, false, fault_at(0, .Bad_Workbook)
	}
	ws_bytes := zip_extract(&ctx.z, ws_entry, &ctx.entry_buf, opts.budget, &ctx.inflated_total, allocator) or_return

	// Single-pass SIMD scan: fall back to full parse on merges, hyperlinks, tables, autoFilters, comments, or CDATA.
	for i := 0; i < len(ws_bytes); {
		rel := bytes.index_byte(ws_bytes[i:], '<')
		if rel < 0 { break }
		p := i + rel + 1
		if p >= len(ws_bytes) { break }
		if ws_bytes[p] == '!' && ((p + 2 < len(ws_bytes) && ws_bytes[p + 1] == '-' && ws_bytes[p + 2] == '-') ||
		   (p + 7 < len(ws_bytes) && string(ws_bytes[p + 1:p + 8]) == "[CDATA[")) {
			return nil, false, nil
		}
		if ws_bytes[p] != '/' && ws_bytes[p] != '?' && ws_bytes[p] != '!' {
			for k := p; k < len(ws_bytes); k += 1 {
				c := ws_bytes[k]
				if c == ':' { p = k + 1; break }
				if c <= ' ' || c == '>' || c == '/' || c == '<' { break }
			}
			rem := ws_bytes[p:]
			if len(rem) > 9 {
				switch rem[0] {
				case 'm', 'h', 't':
					tag := string(rem[:9])
					if (tag == "mergeCell" || tag == "hyperlink" || tag == "tablePart") && (rem[9] <= ' ' || rem[9] == '/' || rem[9] == '>' || rem[9] == 's') {
						return nil, false, nil
					}
				case 'a':
					if len(rem) > 10 && string(rem[:10]) == "autoFilter" && (rem[10] <= ' ' || rem[10] == '/' || rem[10] == '>') {
						return nil, false, nil
					}
				}
			}
		}
		i = p
	}

	st, nerr := new(Xlsx_Stream, allocator)
	if nerr != nil {
		return nil, false, nerr
	}
	st.allocator = allocator
	workbook_init(&st.wb, allocator)
	st.wb.date_1904 = ctx.date_1904
	st.wb.tolerated = ctx.tolerated
	st.wb.has_defined_names = ctx.has_defined_names
	defer if !opened || err != nil {
		xlsx_stream_destroy(st)
	}

	st.sheet_name = strings.clone(ref.name, allocator) or_return
	st.col_offset = sel.col_offset
	st.col_limit = sel.col_limit
	st.row_lo_bound = sel.row_lo
	st.row_hi_bound = sel.row_hi
	st.no_header = sopts.no_header
	st.skip_hidden_rows = .Skip_Hidden_Rows in sopts.flags
	st.header_row = sopts.header_row
	st.steps = ctx.steps
	st.step_limit = ctx.step_limit
	st.budget = opts.budget
	st.mem_limit = DEFAULT_MAX_INFLATE
	if ref.state != .Visible {
		st.wb_flags += {.Hidden_Content}
	}
	if ctx.tolerated {
		st.wb_flags += {.Tolerated}
	}

	st.hdr_cells = make([dynamic]Cell, allocator)
	st.shared_masters = make(map[u32]Xlsx_Shared_Master, 0, allocator)
	st.active_arrays = make([dynamic]Stream_Array_Formula, allocator)
	st.row_cells = make([dynamic]Cell, allocator)
	st.row_formulas = make([dynamic]Parsed_Formula, allocator)
	st.pending_blanks = make([dynamic]Stream_Blank_Row, allocator)
	st.scratch = make([dynamic]u8, allocator)
	st.v_buf = make([dynamic]u8, allocator)
	st.is_buf = make([dynamic]u8, allocator)
	st.f_buf = make([dynamic]u8, allocator)
	st.f_trans_buf = make([dynamic]u8, allocator)
	st.f_ref_buf = make([dynamic]u8, allocator)

	// Move owned buffers out of `ctx` so `ctx` cleanup leaves them alive on `st`.
	st.ss = ctx.ss; ctx.ss = {}
	st.styles = ctx.styles; ctx.styles = {}
	st.ws_buf = ctx.entry_buf; ctx.entry_buf = {}
	// `zip_extract` into `ctx.entry_buf` returns a slice of `ctx.entry_buf` (which may have been
	// resized smaller); ensure `ws_buf` length matches `ws_bytes` exactly.
	if raw_data(ws_bytes) != raw_data(st.ws_buf) || len(ws_bytes) != len(st.ws_buf) {
		// Uncompressed STORE entries return a zero-copy slice into `src` rather than `entry_buf`.
		clear(&st.ws_buf)
		append(&st.ws_buf, ..ws_bytes) or_return
	}

	xml_reader_init(&st.xr, st.ws_buf[:], ctx.max_depth, ctx.lax_utf8, &st.steps, st.step_limit, allocator) or_return
	st.xr_inited = true

	// Scan worksheet preamble up to `<sheetData>`, capturing `<dimension>` and hidden `<col>` flags.
	saw_worksheet := false
	has_dim := false
	dim_chi := 0
	has_col_bounds := st.col_offset > 0 || st.col_limit > 0
	col_lo_i := int(st.col_offset)
	col_hi_i := col_lo_i + int(st.col_limit) - 1 if st.col_limit > 0 else MAX_SHEET_COLS - 1
	for {
		tok := xml_next(&st.xr) or_return
		if tok.kind == .Eof {
			if !saw_worksheet {
				return nil, false, fault_at(0, .Bad_Workbook)
			}
			return nil, false, nil
		}
		if tok.kind != .Start_Elem {
			continue
		}
		loc := xml_tok_local(tok)
		if !saw_worksheet {
			if st.xr.depth <= 1 {
				if loc != "worksheet" {
					return nil, false, fault_at(0, .Bad_Workbook)
				}
				saw_worksheet = true
			}
			continue
		}
		cur_d := st.xr.depth + (1 if tok.self_closing else 0)
		if loc == "dimension" && cur_d == 2 {
			if ra, has_r := xml_find_attr(xml_attrs(&st.xr), "ref"); has_r {
				rv := xml_attr_value(ra, &st.scratch) or_return
				_, has_sh, _, chi, _, _, rok := parse_a1_range(rv)
				if rok && !has_sh {
					has_dim = true
					dim_chi = chi
				}
			}
		} else if loc == "col" && st.xr.depth <= 3 {
			cmin, cmax := u64(0), u64(0)
			chidden := false
			col_ok := true
			for a in xml_attrs(&st.xr) {
				if a.name == "min" || a.name == "max" {
					av := xml_attr_value(a, &st.scratch) or_return
					parsed, pok := parse_uint_range(av, 1, u64(MAX_SHEET_COLS))
					if !pok {
						col_ok = false
						continue
					}
					if a.name == "min" { cmin = parsed } else { cmax = parsed }
				} else if a.name == "hidden" {
					hv := xml_attr_value(a, &st.scratch) or_return
					chidden = xml_bool_true(hv)
				}
			}
			if col_ok && chidden && cmin >= 1 && cmax >= cmin {
				lo_c := cmin - 1
				hi_c := cmax - 1
				if !has_col_bounds || (hi_c >= u64(col_lo_i) && lo_c <= u64(col_hi_i)) {
					st.wb_flags += {.Hidden_Content}
				}
			}
		} else if loc == "sheetData" && cur_d == 2 {
			if tok.self_closing {
				for {
					t2 := xml_next(&st.xr) or_return
					if t2.kind == .Eof { break }
				}
				if st.xr.tolerated {
					st.wb.tolerated = true
					st.wb_flags += {.Tolerated}
				}
				st.eof = true
				opened = true
				return st, true, nil
			}
			st.in_sheet_data = true
			st.sheet_data_depth = st.xr.depth
			st.next_row_num = 1
			break
		}
	}

	// In headed mode, require `<dimension>` so we can verify the header row matches the
	// declared width without scanning the entire sheet (oversized/undersized `<dimension>`
	// or absent-header-row edge cases fall back to `parse_workbook` for 100% parity with `build()`).
	if !st.no_header && !has_dim {
		return nil, false, nil
	}

	// Resolve header row upfront in headed mode (still reading only up to row 1 / `header_row`).
	if !st.no_header {
		dim_w := 0
		if has_dim && dim_chi >= col_lo_i {
			eff_hi := min(dim_chi, col_hi_i)
			if eff_hi >= col_lo_i {
				dim_w = eff_hi - col_lo_i + 1
			}
		}

		seen_pre_hdr := false
		for {
			rnum_u64, rhidden, is_empty, got := xlsx_stream_pull_raw_row(st) or_return
			if !got {
				st.eof = true
				opened = true
				return st, true, nil
			}
			if is_empty {
				if seen_pre_hdr && st.header_row > 0 && rnum_u64 >= u64(st.header_row) {
					return nil, false, nil
				}
				if rhidden && !st.skip_hidden_rows {
					st.wb_flags += {.Hidden_Content}
				}
				continue
			}
			if rnum_u64 < 1 || rnum_u64 > u64(MAX_SHEET_ROWS) {
				return nil, false, tape.Exceeded{at = 0, kind = .Nodes}
			}
			rnum := u32(rnum_u64)
			if st.skip_hidden_rows && rhidden {
				continue
			}
			if rhidden {
				st.wb_flags += {.Hidden_Content}
			}
			if st.header_row > 0 && rnum < u32(st.header_row) {
				seen_pre_hdr = true
				resize(&st.wb.strings, 0)
				continue
			}
			if st.header_row > 0 && rnum > u32(st.header_row) {
				// Absent requested header row: fall back so `sheet_data_rows` + `sheet_effective_width` stay exact.
				return nil, false, nil
			}
			if dim_w <= 0 || len(st.row_cells) != dim_w {
				// Header width differs from `<dimension>` (e.g. oversized/stale `<dimension>` or wider banner): fall back.
				return nil, false, nil
			}
			st.saw_any_row = true
			st.virtual_headers = false
			append(&st.hdr_cells, ..st.row_cells[:]) or_return
			st.width = len(st.hdr_cells)
			st.hdr_str_mark = len(st.wb.strings)
			clear(&st.row_cells)
			clear(&st.row_formulas)
			// Precompute header slab byte footprint once using the shared logical header helper.
			hdr_scratch: [64]u8
			hbytes := u64(0)
			for ci in 0 ..< st.width {
				hname := stream_header_name(st, ci, hdr_scratch[:])
				hbytes += u64(len(hname))
			}
			st.hdr_slab_bytes = hbytes
			break
		}
	}

	if st.xr.tolerated {
		st.wb.tolerated = true
		st.wb_flags += {.Tolerated}
	}
	opened = true
	return st, true, nil
}

// Advances `s.xr` by one `<row>` inside `<sheetData>`. Populates `s.row_cells` and `s.row_formulas`
// for non-empty in-range rows. Drains trailing XML to `.Eof` upon `</sheetData>`.
@(private = "file", require_results)
xlsx_stream_pull_raw_row :: proc(s: ^Xlsx_Stream) -> (row_num: u64, hidden: bool, is_empty: bool, ok: bool, err: tape.Error) {
	if s.eof || !s.in_sheet_data {
		return 0, false, false, false, nil
	}

	has_row_bounds := s.row_lo_bound > 0 || s.row_hi_bound > 0
	has_col_bounds := s.col_offset > 0 || s.col_limit > 0
	col_lo_i := int(s.col_offset)
	col_hi_i := col_lo_i + int(s.col_limit) - 1 if s.col_limit > 0 else MAX_SHEET_COLS - 1

	for {
		tok := xml_next(&s.xr) or_return
		if tok.kind == .Eof {
			return 0, false, false, false, fault_at(0, .Bad_Workbook)
		}
		if tok.kind == .End_Elem && s.xr.depth < s.sheet_data_depth {
			s.in_sheet_data = false
			// Drain remaining XML after `</sheetData>` so malformed trailing tags still fault.
			for {
				t2 := xml_next(&s.xr) or_return
				if t2.kind == .Eof {
					break
				}
			}
			if s.xr.tolerated {
				s.wb.tolerated = true
				s.wb_flags += {.Tolerated}
			}
			s.eof = true
			return 0, false, false, false, nil
		}
		if tok.kind != .Start_Elem {
			continue
		}
		loc := xml_tok_local(tok)
		cur_d := s.xr.depth + (1 if tok.self_closing else 0)
		if loc != "row" || cur_d != s.sheet_data_depth + 1 {
			continue
		}

		rnum := s.next_row_num
		r_has_r := false
		r_hidden := false
		for a in xml_attrs(&s.xr) {
			if a.name == "r" {
				rs := xml_attr_value(a, &s.scratch) or_return
				if rv, rok := parse_uint_range(rs, 1, max(u64)); rok {
					rnum = rv
					r_has_r = true
				}
			} else if a.name == "hidden" {
				hv := xml_attr_value(a, &s.scratch) or_return
				r_hidden = xml_bool_true(hv)
			}
		}
		if s.have_last_row && rnum <= s.last_row_num {
			return 0, false, false, false, fault_at(0, .Bad_Workbook)
		}
		s.next_row_num = rnum + 1 if rnum < max(u64) else max(u64)

		if tok.self_closing {
			s.last_row_num = rnum
			s.have_last_row = true
			row_in_range := !has_row_bounds || (rnum >= u64(s.row_lo_bound) && (s.row_hi_bound == 0 || rnum <= u64(s.row_hi_bound)))
			if !row_in_range {
				continue
			}
			clear(&s.row_cells)
			clear(&s.row_formulas)
			return rnum, r_hidden, true, true, nil
		}

		// Parse cells inside `<row>...</row>`.
		row_depth := s.xr.depth
		clear(&s.row_cells)
		clear(&s.row_formulas)
		resize(&s.wb.strings, s.hdr_str_mark)

		in_cell := false
		cell_depth := 0
		in_v, in_f, in_is, in_is_r, in_is_t := false, false, false, false, false
		v_depth, f_depth, is_depth, is_r_depth, is_t_depth := 0, 0, 0, 0, 0
		is_phonetic := 0
		saw_v, saw_is, saw_f := false, false, false
		f_is_shared, f_is_array, f_has_ref, f_has_si := false, false, false, false
		f_si := u32(0)
		v_raw, is_raw, f_raw := "", "", ""
		v_has_raw, is_has_raw, f_has_raw := false, false, false
		cell_col, next_col := 0, 0
		cell_type := Xlsx_Cell_Type.Number
		cell_style := -1

		row_loop: for {
			rtok := xml_next(&s.xr) or_return
			if rtok.kind == .Eof {
				return 0, false, false, false, fault_at(0, .Bad_Workbook)
			}
			#partial switch rtok.kind {
			case .Start_Elem:
				rloc := xml_tok_local(rtok)
				rd := s.xr.depth + (1 if rtok.self_closing else 0)
				if !in_cell {
					if rloc == "c" && rd == row_depth + 1 {
						col := next_col
						ctype := Xlsx_Cell_Type.Number
						cstyle := -1
						has_r := false
						for a in xml_attrs(&s.xr) {
							if a.name == "r" {
								rs := xml_attr_value(a, &s.scratch) or_return
								pcol, prow, rok := parse_cell_ref(rs)
								if !rok {
									return 0, false, false, false, fault_at(0, .Bad_Cell)
								}
								col = pcol
								if !r_has_r {
									if s.have_last_row && prow <= s.last_row_num {
										return 0, false, false, false, fault_at(0, .Bad_Workbook)
									}
									if prow > rnum {
										rnum = prow
										s.next_row_num = prow + 1 if prow < max(u64) else max(u64)
									}
									r_has_r = true
								}
								has_r = true
							} else if a.name == "t" {
								ts := xml_attr_value(a, &s.scratch) or_return
								pt, tok_ok := xlsx_parse_cell_type(ts)
								if !tok_ok {
									return 0, false, false, false, fault_at(0, .Bad_Cell)
								}
								ctype = pt
							} else if a.name == "s" {
								sv_s := xml_attr_value(a, &s.scratch) or_return
								if sv, sok := parse_uint_range(sv_s, 0, u64(max(int))); sok {
									cstyle = int(sv)
								}
							}
						}
						if !has_r && col >= MAX_SHEET_COLS {
							return 0, false, false, false, tape.Exceeded{at = 0, kind = .Memory}
						}
						next_col = col + 1
						cell_col = col
						cell_type = ctype
						cell_style = cstyle
						clear(&s.v_buf)
						clear(&s.is_buf)
						clear(&s.f_buf)
						clear(&s.f_ref_buf)
						v_raw, v_has_raw = "", false
						is_raw, is_has_raw = "", false
						f_raw, f_has_raw = "", false
						saw_v, saw_is, saw_f = false, false, false
						f_is_shared, f_is_array, f_has_ref, f_has_si = false, false, false, false
						f_si = 0
						in_v, in_f, in_is, in_is_r, in_is_t = false, false, false, false, false
						is_phonetic = 0
						if !rtok.self_closing {
							in_cell = true
							cell_depth = s.xr.depth
						}
					}
					continue
				}
				if rd == cell_depth + 1 {
					if rloc == "f" {
						saw_f = true
						f_is_shared, f_is_array, f_has_ref, f_has_si = false, false, false, false
						f_si = 0
						clear(&s.f_ref_buf)
						for a in xml_attrs(&s.xr) {
							if a.name == "t" {
								tv := xml_attr_value(a, &s.scratch) or_return
								if tv == "shared" { f_is_shared = true } else if tv == "array" { f_is_array = true }
							} else if a.name == "ref" {
								rv := xml_attr_value(a, &s.scratch) or_return
								f_has_ref = true
								clear(&s.f_ref_buf)
								append(&s.f_ref_buf, ..transmute([]u8)rv) or_return
							} else if a.name == "si" {
								sv := xml_attr_value(a, &s.scratch) or_return
								if si_v, sok := parse_uint_range(sv, 0, u64(max(u32))); sok {
									f_has_si = true
									f_si = u32(si_v)
								}
							}
						}
						if !rtok.self_closing {
							in_f = true
							f_depth = s.xr.depth
						}
					} else if rloc == "v" {
						saw_v = true
						if !rtok.self_closing {
							in_v = true
							v_depth = s.xr.depth
						}
					} else if rloc == "is" {
						saw_is = true
						if !rtok.self_closing {
							in_is = true
							is_depth = s.xr.depth
						}
					}
				} else if in_is {
					if rloc == "rPh" && !rtok.self_closing {
						is_phonetic += 1
					} else if is_phonetic == 0 {
						if !in_is_r && rloc == "r" && !rtok.self_closing && s.xr.depth == is_depth + 1 {
							in_is_r = true
							is_r_depth = s.xr.depth
						} else if !in_is_t && rloc == "t" && !rtok.self_closing {
							if (in_is_r && s.xr.depth == is_r_depth + 1) || (!in_is_r && s.xr.depth == is_depth + 1) {
								in_is_t = true
								is_t_depth = s.xr.depth
							}
						}
					}
				}

			case .End_Elem:
				if in_cell {
					if in_v && s.xr.depth < v_depth { in_v = false }
					if in_f && s.xr.depth < f_depth { in_f = false }
					if in_is {
						if in_is_t && s.xr.depth < is_t_depth { in_is_t = false }
						if in_is_r && s.xr.depth < is_r_depth { in_is_r = false }
						if is_phonetic > 0 && xml_tok_local(rtok) == "rPh" { is_phonetic -= 1 }
						if s.xr.depth < is_depth { in_is, in_is_r, in_is_t, is_phonetic = false, false, false, 0 }
					}
					if s.xr.depth < cell_depth {
						in_cell = false
						in_v, in_f, in_is, in_is_r, in_is_t, is_phonetic = false, false, false, false, false, 0

						row_in_range := !has_row_bounds || (rnum >= u64(s.row_lo_bound) && (s.row_hi_bound == 0 || rnum <= u64(s.row_hi_bound)))
						col_in_range := !has_col_bounds || (cell_col >= col_lo_i && cell_col <= col_hi_i)

						if saw_f {
							f_text := text_accum_str(f_raw, f_has_raw, s.f_buf[:])
							is_master := f_is_shared && f_has_ref && f_has_si
							is_slave := f_is_shared && !f_has_ref && f_has_si && len(f_text) == 0
							if is_master && len(f_text) > 0 && rnum <= u64(MAX_SHEET_ROWS) {
								if prev, exists := s.shared_masters[f_si]; exists {
									delete(prev.text, s.allocator)
								}
								fc := strings.clone(f_text, s.allocator) or_return
								if rerr := reserve(&s.shared_masters, len(s.shared_masters) + 1); rerr != nil {
									delete(fc, s.allocator)
									return 0, false, false, false, rerr
								}
								s.shared_masters[f_si] = Xlsx_Shared_Master{col = cell_col, row = u32(rnum), text = fc}
							}
							if f_is_array && f_has_ref && len(s.f_ref_buf) > 0 && len(f_text) > 0 {
								_, has_sh, aclo, achi, arlo, arhi, aok := parse_a1_range(string(s.f_ref_buf[:]))
								if aok && !has_sh && (arlo != arhi || aclo != achi) {
									ft_owned: string
									if f_text[0] == '=' {
										ft_owned = strings.clone(f_text, s.allocator) or_return
									} else {
										ft_owned = strings.concatenate({"=", f_text}, s.allocator) or_return
									}
									if _, aerr := append(&s.active_arrays, Stream_Array_Formula{
										row_lo = arlo, row_hi = arhi, col_lo = aclo, col_hi = achi, text = ft_owned,
									}); aerr != nil {
										delete(ft_owned, s.allocator)
										return 0, false, false, false, aerr
									}
								}
							}
							if row_in_range && col_in_range && rnum <= u64(MAX_SHEET_ROWS) {
								s.wb.has_formulas = true
								clear(&s.f_trans_buf)
								resolved_f := f_text
								if is_slave {
									if sm, ok_sm := s.shared_masters[f_si]; ok_sm {
										translate_shared_formula(sm.text, cell_col - sm.col, int(rnum) - int(sm.row), &s.f_trans_buf) or_return
										resolved_f = string(s.f_trans_buf[:])
									}
								}
								if len(resolved_f) > 0 {
									flo, fn: u32
									if resolved_f[0] == '=' {
										flo, fn = wb_intern(&s.wb, resolved_f, s.budget) or_return
									} else {
										clear(&s.scratch)
										append(&s.scratch, '=') or_return
										append(&s.scratch, ..transmute([]u8)resolved_f) or_return
										flo, fn = wb_intern(&s.wb, string(s.scratch[:]), s.budget) or_return
									}
									append(&s.row_formulas, Parsed_Formula{
										row_num = u32(rnum),
										col     = u32(cell_col),
										text_lo = flo,
										text_n  = fn,
									}) or_return
								}
							}
						}

						if !row_in_range || !col_in_range {
							continue
						}
						v_text := text_accum_str(v_raw, v_has_raw, s.v_buf[:])
						is_text := text_accum_str(is_raw, is_has_raw, s.is_buf[:])
						cell := xlsx_finish_cell(&s.wb, &s.ss, &s.styles, cell_type, cell_style, v_text, is_text, saw_v, saw_is, s.budget) or_return
						if saw_f && cell.kind == .Empty {
							s.wb.has_missing_cached_formulas = true
						}
						if cell.kind != .Empty {
							log_col := cell_col - col_lo_i
							if log_col < 0 || log_col >= MAX_SHEET_COLS {
								return 0, false, false, false, tape.Exceeded{at = 0, kind = .Memory}
							}
							if log_col >= len(s.row_cells) {
								old_n := len(s.row_cells)
								resize(&s.row_cells, log_col + 1) or_return
								for k in old_n ..< log_col {
									s.row_cells[k] = {kind = .Empty}
								}
							}
							s.row_cells[log_col] = cell
						}
					}
				} else if s.xr.depth < row_depth {
					if s.have_last_row && rnum <= s.last_row_num {
						return 0, false, false, false, fault_at(0, .Bad_Workbook)
					}
					s.last_row_num = rnum
					s.have_last_row = true
					row_in_range := !has_row_bounds || (rnum >= u64(s.row_lo_bound) && (s.row_hi_bound == 0 || rnum <= u64(s.row_hi_bound)))
					if !row_in_range {
						break row_loop
					}
					trim_n := len(s.row_cells)
					for trim_n > 0 && s.row_cells[trim_n - 1].kind == .Empty {
						trim_n -= 1
					}
					resize(&s.row_cells, trim_n) or_return
					if trim_n > 0 && (rnum < 1 || rnum > u64(MAX_SHEET_ROWS)) {
						return 0, false, false, false, tape.Exceeded{at = 0, kind = .Nodes}
					}
					return rnum, r_hidden, trim_n == 0, true, nil
				}

			case .Text:
				if in_cell {
					if in_v {
						text_accum_push(&v_raw, &v_has_raw, &s.v_buf, rtok, s.mem_limit) or_return
					} else if in_f {
						text_accum_push(&f_raw, &f_has_raw, &s.f_buf, rtok, s.mem_limit) or_return
					} else if in_is && in_is_t && is_phonetic == 0 {
						text_accum_push(&is_raw, &is_has_raw, &s.is_buf, rtok, s.mem_limit) or_return
					}
				}
			}
		}
	}
}

@(private = "file")
stream_formula_at :: proc "contextless" (
	s: ^Xlsx_Stream,
	row_num: u32,
	col: u32,
	override_formulas: []Stream_Owned_Formula,
) -> (text: string, found: bool) {
	if override_formulas != nil {
		for f in override_formulas {
			if f.col == col && len(f.text) > 0 {
				return f.text, true
			}
		}
	} else {
		for f in s.row_formulas {
			if f.row_num == row_num && f.col == col && f.text_n > 0 {
				return wb_str(&s.wb, f.text_lo, f.text_n), true
			}
		}
	}
	for af in s.active_arrays {
		if row_num >= af.row_lo && row_num <= af.row_hi && int(col) >= af.col_lo && int(col) <= af.col_hi && len(af.text) > 0 {
			return af.text, true
		}
	}
	return "", false
}

@(private = "file", require_results)
xlsx_stream_build_row_doc :: proc(
	s: ^Xlsx_Stream,
	row_num: u32,
	rcells: []Cell,
	rhidden: bool,
	override_formulas: []Stream_Owned_Formula,
	f: ^tape.Format,
	keep_origins: bool,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	row_flags := s.wb_flags
	if rhidden {
		row_flags += {.Hidden_Content}
	}
	if s.wb.tolerated {
		row_flags += {.Tolerated}
	}
	if s.wb.has_styles {
		row_flags += {.Styled_Cells}
	}
	if s.wb.has_formulas {
		row_flags += {.Formulas}
	}
	if s.wb.has_missing_cached_formulas {
		row_flags += {.Missing_Cached_Formulas}
	}
	if s.wb.has_defined_names {
		row_flags += {.Defined_Names}
	}
	row_present: tape.Facts
	has_row_f := len(override_formulas) > 0 || (override_formulas == nil && len(s.row_formulas) > 0) || len(s.active_arrays) > 0
	for c in rcells {
		if c.kind == .String && c.date_kind != .None {
			row_flags += {.Dates}
			row_present += {.Tag}
			break
		}
	}

	if s.no_header {
		cn := len(rcells)
		slab_bytes := u64(0)
		for cell, ci in rcells {
			slab_bytes += cell_slab_bytes(cell)
			if has_row_f {
				if ft, ok := stream_formula_at(s, row_num, s.col_offset + u32(ci), override_formulas); ok {
					slab_bytes += u64(len(ft))
				}
			}
		}
		total := 1 + cn
		nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
		nodes[0] = {n = u32(total), kind = .Array, role = .Value, spelling = u16(min(cn, int(tape.MAX_CHILDREN)))}
		counts: []tape.Child_Count
		if cn >= int(tape.MAX_CHILDREN) {
			craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return {}, cerr }
			counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
			counts[0] = {node = tape.ROOT, count = u32(cn)}
		}
		slab_raw, serr := tape.alloc_exact(max(int(slab_bytes), 1), 8, balloc)
		if serr != nil { return {}, serr }
		slab := slab_raw[:int(slab_bytes)]
		slab_pos := u64(0)
		facts_dyn := make([dynamic]tape.Fact, balloc)
		for ci in 0 ..< cn {
			vnode := tape.Node_Index(1 + ci)
			nodes[vnode] = cell_to_node_slab(&s.wb, rcells[ci], slab, &slab_pos)
			if has_row_f {
				if ft, ok := stream_formula_at(s, row_num, s.col_offset + u32(ci), override_formulas); ok {
					flo := slab_write_bytes(slab, &slab_pos, transmute([]u8)ft)
					append(&facts_dyn, tape.Fact{node = vnode, kind = .Formula, lo = flo, n = u32(len(ft))}) or_return
					row_present += {.Formula}
					row_flags += {.Formulas}
				}
			}
		}
		row_ext: ^tape.Doc_Ext
		if keep_origins {
			row_ext = make_single_row_sheet_ext_raw(s.sheet_name, row_num, nil, s.col_offset, s.col_limit, true, balloc) or_return
		}
		return {
			src        = slab[:int(slab_pos)],
			nodes      = nodes,
			facts      = facts_dyn[:],
			counts     = counts,
			format     = f,
			flags      = row_flags,
			present    = row_present,
			root_close = slab_pos,
			ext        = row_ext,
			allocator  = balloc,
		}, nil
	}

	// Headed row -> `.Object` with `ncols` key-value pairs.
	ncols := max(s.width, len(rcells))
	if s.col_limit > 0 {
		ncols = min(ncols, int(s.col_limit))
	}
	slab_bytes := s.hdr_slab_bytes
	hdr_scratch: [64]u8
	if ncols > s.width {
		for ci in s.width ..< ncols {
			hname := stream_header_name(s, ci, hdr_scratch[:])
			slab_bytes += u64(len(hname))
		}
	}
	limit := min(len(rcells), ncols)
	for ci in 0 ..< limit {
		slab_bytes += cell_slab_bytes(rcells[ci])
	}
	if has_row_f {
		for ci in 0 ..< ncols {
			if ft, ok := stream_formula_at(s, row_num, s.col_offset + u32(ci), override_formulas); ok {
				slab_bytes += u64(len(ft))
			}
		}
	}

	total := 1 + 2 * ncols
	nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
	nodes[0] = {n = u32(total), kind = .Object, role = .Value, spelling = u16(min(ncols, int(tape.MAX_CHILDREN)))}
	counts: []tape.Child_Count
	if ncols >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
		counts[0] = {node = tape.ROOT, count = u32(ncols)}
	}
	slab_raw, serr := tape.alloc_exact(max(int(slab_bytes), 1), 8, balloc)
	if serr != nil { return {}, serr }
	slab := slab_raw[:int(slab_bytes)]
	slab_pos := u64(0)
	facts_dyn := make([dynamic]tape.Fact, balloc)

	for ci in 0 ..< ncols {
		hname := stream_header_name(s, ci, hdr_scratch[:])
		klo := slab_write_bytes(slab, &slab_pos, transmute([]u8)hname)
		nodes[1 + 2 * ci] = {lo = klo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(&s.wb, hname)}
		vc := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
		vnode := tape.Node_Index(1 + 2 * ci + 1)
		nodes[vnode] = cell_to_node_slab(&s.wb, vc, slab, &slab_pos)
		if has_row_f {
			if ft, ok := stream_formula_at(s, row_num, s.col_offset + u32(ci), override_formulas); ok {
				flo := slab_write_bytes(slab, &slab_pos, transmute([]u8)ft)
				append(&facts_dyn, tape.Fact{node = vnode, kind = .Formula, lo = flo, n = u32(len(ft))}) or_return
				row_present += {.Formula}
				row_flags += {.Formulas}
			}
		}
	}

	row_ext: ^tape.Doc_Ext
	if keep_origins {
		row_ext = make_single_row_sheet_ext_raw(s.sheet_name, row_num, nil, s.col_offset, s.col_limit, false, balloc) or_return
	}
	return {
		src        = slab[:int(slab_pos)],
		nodes      = nodes,
		facts      = facts_dyn[:],
		counts     = counts,
		format     = f,
		flags      = row_flags,
		present    = row_present,
		root_close = slab_pos,
		ext        = row_ext,
		allocator  = balloc,
	}, nil
}

// Pulls the next streamed row document from `s`, handling pending interior blank rows and deferred rows.
@(private, require_results)
xlsx_stream_next_doc :: proc(
	s: ^Xlsx_Stream,
	f: ^tape.Format,
	keep_origins: bool,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, ok: bool, err: tape.Error) {
	// 1. Drain any buffered interior blank rows that precede a deferred non-empty row.
	if s.has_deferred_row {
		if s.blank_emit_idx < len(s.pending_blanks) {
			b := s.pending_blanks[s.blank_emit_idx]
			if b.row_num < 1 || b.row_num > u64(MAX_SHEET_ROWS) {
				stream_clear_pending_blanks(s)
				return {}, false, tape.Exceeded{at = 0, kind = .Nodes}
			}
			d := xlsx_stream_build_row_doc(s, u32(b.row_num), nil, b.hidden, b.formulas, f, keep_origins, balloc) or_return
			s.blank_emit_idx += 1
			if s.blank_emit_idx >= len(s.pending_blanks) {
				stream_clear_pending_blanks(s)
			}
			return d, true, nil
		}
		s.has_deferred_row = false
		d := xlsx_stream_build_row_doc(s, s.deferred_row_num, s.row_cells[:], s.deferred_hidden, nil, f, keep_origins, balloc) or_return
		return d, true, nil
	}

	if s.eof {
		return {}, false, nil
	}

	// 2. Pull rows from XML until we hit the next non-empty visible row (or EOF).
	for {
		rnum_u64, rhidden, is_empty, got := xlsx_stream_pull_raw_row(s) or_return
		if !got {
			// Trailing blank rows (including any past MAX_SHEET_ROWS) are dropped at EOF.
			stream_clear_pending_blanks(s)
			return {}, false, nil
		}
		if s.no_header && s.header_row > 0 && rnum_u64 < u64(s.header_row) {
			continue
		}
		if is_empty {
			if s.skip_hidden_rows && rhidden {
				continue
			}
			if s.saw_any_row || s.no_header {
				b_forms: []Stream_Owned_Formula
				if len(s.row_formulas) > 0 {
					fl := make([]Stream_Owned_Formula, len(s.row_formulas), s.allocator) or_return
					for rf, fi in s.row_formulas {
						cp, cerr := strings.clone(wb_str(&s.wb, rf.text_lo, rf.text_n), s.allocator)
						if cerr != nil {
							for j in 0 ..< fi { delete(fl[j].text, s.allocator) }
							delete(fl, s.allocator)
							return {}, false, cerr
						}
						fl[fi] = {col = rf.col, text = cp}
					}
					b_forms = fl
				}
				if _, aerr := append(&s.pending_blanks, Stream_Blank_Row{row_num = rnum_u64, hidden = rhidden, formulas = b_forms}); aerr != nil {
					for bf in b_forms { delete(bf.text, s.allocator) }
					delete(b_forms, s.allocator)
					return {}, false, aerr
				}
			} else if rhidden {
				s.wb_flags += {.Hidden_Content}
			}
			continue
		}
		if s.skip_hidden_rows && rhidden {
			continue
		}
		rnum := u32(rnum_u64)
		s.saw_any_row = true
		if len(s.pending_blanks) > 0 {
			s.has_deferred_row = true
			s.deferred_row_num = rnum
			s.deferred_hidden = rhidden
			b := s.pending_blanks[0]
			if b.row_num < 1 || b.row_num > u64(MAX_SHEET_ROWS) {
				stream_clear_pending_blanks(s)
				return {}, false, tape.Exceeded{at = 0, kind = .Nodes}
			}
			d := xlsx_stream_build_row_doc(s, u32(b.row_num), nil, b.hidden, b.formulas, f, keep_origins, balloc) or_return
			s.blank_emit_idx = 1
			if s.blank_emit_idx >= len(s.pending_blanks) {
				stream_clear_pending_blanks(s)
			}
			return d, true, nil
		}
		d := xlsx_stream_build_row_doc(s, rnum, s.row_cells[:], rhidden, nil, f, keep_origins, balloc) or_return
		return d, true, nil
	}
}
