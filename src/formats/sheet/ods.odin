package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// OpenDocument Spreadsheet (`.ods`) archive and `content.xml` parser.

@(private) ODS_MIMETYPE     :: "application/vnd.oasis.opendocument.spreadsheet"
@(private) MAX_SPACE_REPEAT :: u64(65_536)

// Opens an ODS ZIP archive, validates optional `mimetype`, and extracts optional `styles.xml`
// and required `content.xml`. Returned slices alias either `styles_buf`/`content_buf` or `src`.
@(private, require_results)
ods_extract_archive_xml :: proc(
	src: []u8,
	budget: tape.Budget,
	styles_buf: ^[dynamic]u8,
	content_buf: ^[dynamic]u8,
	steps: ^u64,
	allocator: runtime.Allocator,
) -> (styles_bytes: []u8, content_bytes: []u8, err: tape.Error) {
	inflated_total := u64(0)
	z := zip_open(src, budget, allocator, steps) or_return
	defer zip_destroy(&z)

	if mt_entry, has_mt := zip_find(&z, "mimetype"); has_mt {
		mt_bytes := zip_extract(&z, mt_entry, content_buf, budget, &inflated_total, allocator) or_return
		if string(mt_bytes) != ODS_MIMETYPE {
			return nil, nil, fault_at(u64(mt_entry.local_offset), .Bad_Mimetype)
		}
	}

	if st_entry, has_st := zip_find(&z, "styles.xml"); has_st {
		styles_bytes = zip_extract(&z, st_entry, styles_buf, budget, &inflated_total, allocator) or_return
	}
	content_entry, has_content := zip_find(&z, "content.xml")
	if !has_content {
		return nil, nil, fault_at(0, .Bad_Workbook)
	}
	content_bytes = zip_extract(&z, content_entry, content_buf, budget, &inflated_total, allocator) or_return
	return styles_bytes, content_bytes, nil
}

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

	entry_buf := make([dynamic]u8, allocator)
	defer delete(entry_buf)
	styles_buf := make([dynamic]u8, allocator)
	defer delete(styles_buf)
	styles_bytes, content_bytes := ods_extract_archive_xml(src, opts.budget, &styles_buf, &entry_buf, &steps, allocator) or_return

	// 3. Resolve target sheet index and optional range/defined-name bounds.
	target_idx := -1
	target_col_offset := u32(0)
	target_col_limit := u32(0)
	target_row_lo := u32(0)
	target_row_hi := u32(0)
	if !sopts.all_sheets {
		if sopts.selector == .Sheet && sopts.sheet == "" && .Skip_Hidden_Sheets not_in sopts.flags {
			target_idx = 0
		} else {
			names := make([dynamic]string, allocator)
			states := make([dynamic]Sheet_State, allocator)
			defer {
				for nm in names { delete(nm, allocator) }
				delete(names)
				delete(states)
			}
			ods_collect_table_names(content_bytes, styles_bytes, &names, &states, max_depth, lax_utf8, &steps, step_limit, allocator) or_return

			pick_sheet :: proc(names: []string, states: []Sheet_State, sh_name: string, has_sh: bool, skip_hidden: bool) -> (idx: int, ok: bool) {
				if has_sh {
					idx, ok = select_sheet_index(names, sh_name)
				} else if skip_hidden {
					for stt, i in states {
						if stt == .Visible { return i, true }
					}
					return -1, false
				} else if len(names) > 0 {
					return 0, true
				}
				if !ok || (skip_hidden && states[idx] != .Visible) {
					return -1, false
				}
				return idx, true
			}

			switch sopts.selector {
			case .Sheet:
				idx, ok := pick_sheet(names[:], states[:], sopts.sheet, sopts.sheet != "", .Skip_Hidden_Sheets in sopts.flags)
				if !ok { return fault_at(0, .Sheet_Not_Found) }
				target_idx = idx
			case .Range:
				sh_buf := make([dynamic]u8, allocator)
				defer delete(sh_buf)
				sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(sopts.sheet, &sh_buf, allow_open = true)
				if !rok {
					sh_name, has_sh, clo, chi, rlo, rhi, rok = parse_ods_cell_range(sopts.sheet, &sh_buf)
				}
				if !rok { return tape.Bad_Option{"sheet"} }
				idx, ok := pick_sheet(names[:], states[:], sh_name, has_sh, .Skip_Hidden_Sheets in sopts.flags)
				if !ok { return fault_at(0, .Sheet_Not_Found) }
				target_idx = idx
				target_col_offset = u32(clo)
				target_col_limit = u32(chi - clo + 1) if chi >= clo else u32(0)
				target_row_lo = rlo
				target_row_hi = rhi
			case .Defined_Name:
				if len(sopts.sheet) == 0 { return tape.Bad_Option{"sheet"} }
				addr, base_addr, found_dn := ods_find_named_range(content_bytes, sopts.sheet, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
				defer delete(addr, allocator)
				defer delete(base_addr, allocator)
				if !found_dn { return fault_at(0, .Sheet_Not_Found) }
				sh_buf := make([dynamic]u8, allocator)
				defer delete(sh_buf)
				sh_name, has_sh, clo, chi, rlo, rhi, rok := parse_ods_cell_range(addr, &sh_buf)
				if !rok { return fault_at(0, .Sheet_Not_Found) }
				if !has_sh && len(base_addr) > 0 {
					bsh, has_bsh, _, _, _, _, bok := parse_ods_cell_range(base_addr, &sh_buf)
					if bok && has_bsh {
						sh_name, has_sh = bsh, true
					}
				}
				idx, ok := pick_sheet(names[:], states[:], sh_name, has_sh, .Skip_Hidden_Sheets in sopts.flags)
				if !ok { return fault_at(0, .Sheet_Not_Found) }
				target_idx = idx
				target_col_offset = u32(clo)
				target_col_limit = u32(chi - clo + 1) if chi >= clo else u32(0)
				target_row_lo = rlo
				target_row_hi = rhi
			case .Table:
				return tape.Bad_Option{"sheet"}
			}
		}
	}

	// 4. Parse `content.xml` and materialize selected table(s).
	has_bounds := target_col_offset > 0 || target_col_limit > 0 || target_row_lo > 0 || target_row_hi > 0
	extra := Ods_Parse_Extra{
		bounds = {
			col_offset = target_col_offset,
			col_limit  = target_col_limit,
			row_lo     = target_row_lo,
			row_hi     = target_row_hi,
		},
		has_bounds    = has_bounds,
		row_links     = make([dynamic]Ods_Row_Link, allocator),
		cell_link_buf = make([dynamic]u8, allocator),
	}
	ods_style_init(&extra.styles, true, true, allocator)
	defer {
		ods_style_destroy(&extra.styles)
		delete(extra.row_links)
		delete(extra.cell_link_buf)
	}
	if len(styles_bytes) > 0 {
		if stol := ods_style_parse_xml(&extra.styles, styles_bytes, max_depth, lax_utf8, &steps, step_limit, allocator) or_return; stol {
			wb.tolerated = true
		}
	}
	found_tables := 0
	tol := ods_parse_content_xml(
		content_bytes,
		wb,
		sopts.all_sheets,
		.Skip_Hidden_Sheets in sopts.flags,
		sopts.no_header,
		target_idx,
		&extra,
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
// `styles.xml` and `content.xml` table styles with `table:display="false"`.
@(private = "file", require_results)
ods_collect_table_names :: proc(
	xml_bytes: []u8,
	styles_bytes: []u8,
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
	if len(styles_bytes) > 0 {
		_ = ods_style_parse_xml(&styles, styles_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	}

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
					nm, is_hidden := ods_parse_table_attrs(xml_attrs(&xr), &styles.hidden_sheets, &scratch) or_return
					stt := Sheet_State.Hidden if is_hidden else Sheet_State.Visible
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

// Parses an ODF cell range address such as `$Sheet1.$A$1:$Sheet1.$C$5`, `$'My Sheet'.$A$1:.$C$5`,
// `Sheet1.A1:C5`, `$Sheet1.$A:$D`, `$Sheet1.$2:$10`, or `$Sheet1.$A$1`. Falls back to A1 `!` syntax.
@(private)
parse_ods_cell_range :: proc(
	raw: string,
	sheet_buf: ^[dynamic]u8 = nil,
) -> (sheet_name: string, has_sheet: bool, col_lo, col_hi: int, row_lo, row_hi: u32, ok: bool) {
	s := strings.trim_space(strip_ods_formula_ns(raw))
	if len(s) > 0 && s[0] == '=' {
		s = strings.trim_space(s[1:])
	}
	// ODF formulas/expressions sometimes wrap cell addresses in `[...]`.
	if len(s) >= 2 && s[0] == '[' && s[len(s) - 1] == ']' {
		s = strings.trim_space(s[1:len(s) - 1])
	}
	if len(s) == 0 {
		return "", false, 0, 0, 0, 0, false
	}

	// Parse a single ODF endpoint `[ [$] ( 'Sheet ''Name''' | Sheet ) ] . <ref>` (or bare `<ref>`).
	split_ods_endpoint :: proc(
		ep: string,
		sheet_buf: ^[dynamic]u8,
	) -> (sh: string, has_sh: bool, ref: string, ep_ok: bool) {
		p := strings.trim_space(ep)
		if len(p) == 0 { return "", false, "", false }
		if p[0] == '.' {
			return "", false, p[1:], len(p) > 1
		}
		start := 0
		if p[0] == '$' { start = 1 }
		if start < len(p) && p[start] == '\'' {
			i := start + 1
			has_escaped := false
			found_end := false
			for i < len(p) {
				if p[i] == '\'' {
					if i + 1 < len(p) && p[i + 1] == '\'' {
						has_escaped = true
						i += 2
						continue
					}
					found_end = true
					break
				}
				i += 1
			}
			if !found_end || i + 1 >= len(p) || p[i + 1] != '.' {
				return "", false, "", false
			}
			inner := p[start + 1:i]
			if has_escaped && sheet_buf != nil {
				clear(sheet_buf)
				k := 0
				for k < len(inner) {
					if inner[k] == '\'' && k + 1 < len(inner) && inner[k + 1] == '\'' {
						if _, aerr := append(sheet_buf, '\''); aerr != nil { return "", false, "", false }
						k += 2
					} else {
						if _, aerr := append(sheet_buf, inner[k]); aerr != nil { return "", false, "", false }
						k += 1
					}
				}
				sh = string(sheet_buf[:])
			} else {
				sh = inner
			}
			return sh, len(sh) > 0, p[i + 2:], i + 2 < len(p)
		}
		if dot := strings.index_byte(p, '.'); dot >= 0 {
			name := p[start:dot]
			return name, len(name) > 0, p[dot + 1:], dot + 1 < len(p)
		}
		return "", false, p, true
	}

	// Find `:` outside single-quoted sheet names.
	colon := -1
	in_q := false
	for k := 0; k < len(s); k += 1 {
		if s[k] == '\'' {
			if in_q && k + 1 < len(s) && s[k + 1] == '\'' {
				k += 1
				continue
			}
			in_q = !in_q
		} else if !in_q && s[k] == ':' {
			colon = k
			break
		}
	}

	if colon < 0 {
		sh, has_sh, ref, eok := split_ods_endpoint(s, sheet_buf)
		if eok {
			if clo, chi, rlo, rhi, bok := parse_a1_bounds(ref, allow_open = true); bok {
				return sh, has_sh, clo, chi, rlo, rhi, true
			}
		}
		return parse_a1_range(s, sheet_buf, allow_open = true)
	}

	sh1, has_sh1, ref1, ok1 := split_ods_endpoint(s[:colon], sheet_buf)
	_, _, ref2, ok2 := split_ods_endpoint(s[colon + 1:], nil)
	if ok1 && ok2 {
		// Reassemble `<ref1>:<ref2>` on stack for `parse_a1_bounds`.
		if len(ref1) + 1 + len(ref2) <= 64 {
			buf: [64]u8 = ---
			copy(buf[:len(ref1)], ref1)
			buf[len(ref1)] = ':'
			copy(buf[len(ref1) + 1:], ref2)
			if clo, chi, rlo, rhi, bok := parse_a1_bounds(string(buf[:len(ref1) + 1 + len(ref2)]), allow_open = true); bok {
				return sh1, has_sh1, clo, chi, rlo, rhi, true
			}
		}
	}
	return parse_a1_range(s, sheet_buf, allow_open = true)
}

// Extracts the sheet name prefix from an ODF range address (e.g. `"$Main.$A$1:$B$2"` -> `"Main"`).
@(private)
ods_range_sheet_name :: proc(raw: string, buf: ^[dynamic]u8) -> string {
	sh_part, has_sh, _, _, _, _, rok := parse_ods_cell_range(raw, buf)
	if !rok || !has_sh {
		dot := strings.index_byte(raw, '.')
		return strings.trim(raw[:dot] if dot > 0 else "", "'$")
	}
	return sh_part
}

// Scans `<table:named-expressions>` in ODS `content.xml` for a named range or named expression
// matching `target_name` (ASCII case-insensitive).
@(private = "file", require_results)
ods_find_named_range :: proc(
	xml_bytes: []u8,
	target_name: string,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (addr, base_addr: string, found: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	name_buf := make([dynamic]u8, allocator)
	defer delete(name_buf)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return "", "", false, nil
		}
		if tok.kind != .Start_Elem { continue }
		loc := xml_tok_local(tok)
		if loc != "named-range" && loc != "named-expression" { continue }
		attrs := xml_attrs(&xr)
		na, has_n := ods_find_attr(attrs, "table:name", "name")
		if !has_n { continue }
		nm := xml_attr_value(na, &name_buf) or_return
		if !spell.ascii_eq_fold(nm, target_name) { continue }
		va: Xml_Attr
		has_v: bool
		if loc == "named-range" {
			va, has_v = ods_find_attr(attrs, "table:cell-range-address", "cell-range-address")
		} else {
			va, has_v = ods_find_attr(attrs, "table:expression", "expression")
		}
		if !has_v { continue }
		val_s := xml_attr_value(va, &scratch) or_return
		addr_c := strings.clone(val_s, allocator) or_return
		base_c := ""
		if ba, has_b := ods_find_attr(attrs, "table:base-cell-address", "base-cell-address"); has_b {
			bs := xml_attr_value(ba, &scratch) or_return
			var_c, cerr := strings.clone(bs, allocator)
			if cerr != nil {
				delete(addr_c, allocator)
				return "", "", false, cerr
			}
			base_c = var_c
		}
		return addr_c, base_c, true, nil
	}
}

@(private = "file")
Ods_Range_Bounds :: struct {
	col_offset: u32,
	col_limit:  u32,
	row_lo:     u32,
	row_hi:     u32,
}

@(private = "file")
Ods_Parse_Extra :: struct {
	styles:        Ods_Style_State,
	bounds:        Ods_Range_Bounds,
	has_bounds:    bool,
	cell_has_link: bool,
	row_links:     [dynamic]Ods_Row_Link,
	cell_link_buf: [dynamic]u8,
}

@(private = "file", require_results)
ods_parse_content_xml :: proc(
	xml_bytes: []u8,
	wb: ^Parsed_Workbook,
	all_sheets: bool,
	skip_hidden_sheets: bool,
	no_header: bool,
	target_idx: int,
	extra: ^Ods_Parse_Extra,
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

	styles := &extra.styles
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
	saw_named_exprs := false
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
	cell_has_formula := false
	cell_depth := 0
	cell_rep := u64(1)
	cell_col_start := u64(0)
	cell_vtype := Ods_Value_Type.None
	val_attr_raw := ""
	has_val_attr := false
	in_annot := false
	annot_depth := 0

	record_ods_link :: #force_no_inline proc(
		attrs: []Xml_Attr,
		extra: ^Ods_Parse_Extra,
		scratch: ^[dynamic]u8,
	) -> tape.Error {
		if ha, has_href := ods_find_attr(attrs, "xlink:href", "href"); has_href {
			hv := xml_attr_value(ha, scratch) or_return
			if len(hv) > 0 {
				clear(&extra.cell_link_buf)
				append(&extra.cell_link_buf, ..transmute([]u8)hv) or_return
				extra.cell_has_link = true
			}
		}
		return nil
	}

	commit_ods_link :: #force_no_inline proc(
		wb: ^Parsed_Workbook,
		extra: ^Ods_Parse_Extra,
		cell_col_start, cell_rep: u64,
		budget: tape.Budget,
	) -> tape.Error {
		extra.cell_has_link = false
		if len(extra.cell_link_buf) > 0 && cell_col_start < u64(MAX_SHEET_COLS) {
			llo, ln := wb_intern(wb, string(extra.cell_link_buf[:]), budget) or_return
			append(&extra.row_links, Ods_Row_Link{
				col_lo  = u32(cell_col_start),
				rep     = cell_rep,
				text_lo = llo,
				text_n  = ln,
			}) or_return
		}
		return nil
	}

	ods_cell_in_bounds :: #force_no_inline proc "contextless" (b: ^Ods_Range_Bounds, row_rep, c_start, rep: u64) -> bool {
		if row_rep == 0 { return false }
		if b.col_offset == 0 && b.col_limit == 0 { return true }
		c_lo := u64(b.col_offset)
		c_hi_excl := min(c_lo + u64(b.col_limit), u64(MAX_SHEET_COLS)) if b.col_limit > 0 else u64(MAX_SHEET_COLS)
		c_end := c_start + min(rep, u64(MAX_SHEET_COLS) - min(c_start, u64(MAX_SHEET_COLS)))
		return c_end > c_lo && c_start < c_hi_excl
	}

	ods_row_bounds_clip :: #force_no_inline proc "contextless" (b: ^Ods_Range_Bounds, row_start, next_row_num, rep: u64) -> (eff_start, eff_rep: u64, in_row: bool) {
		if b.row_lo == 0 && b.row_hi == 0 {
			return row_start, rep, true
		}
		row_end := next_row_num - 1
		r_lo := u64(b.row_lo) if b.row_lo > 0 else u64(1)
		r_hi := u64(b.row_hi) if b.row_hi > 0 else row_end
		if row_end < r_lo || row_start > r_hi {
			return row_start, 0, false
		}
		es := max(row_start, r_lo)
		ee := min(row_end, r_hi)
		return es, ee - es + 1, true
	}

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
			if saw_named_exprs && len(wb.sheets) > 0 {
				wb.has_defined_names = true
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
					ods_style_start(styles, &xr, tok, loc, &scratch) or_return
				}
				continue
			}

			if !in_selected_table {
				cur_depth := xr.depth + (1 if tok.self_closing else 0)
				if (loc == "named-range" || loc == "named-expression") && cur_depth == ss_depth + 2 {
					saw_named_exprs = true
				} else if loc == "database-range" && cur_depth == ss_depth + 2 {
					attrs := xml_attrs(&xr)
					if df_a, has_df := ods_find_attr(attrs, "table:display-filter-buttons", "display-filter-buttons"); has_df {
						df_s := xml_attr_value(df_a, &scratch) or_return
						if xml_bool_true(df_s) && len(wb.sheets) > 0 {
							if tr_a, has_tr := ods_find_attr(attrs, "table:target-range-address", "target-range-address"); has_tr {
								tr_s := xml_attr_value(tr_a, &scratch) or_return
								sh_part := ods_range_sheet_name(tr_s, &val_attr_buf)
								if len(sh_part) == 0 {
									wb.has_autofilter = true
								} else {
									for &sh in wb.sheets {
										if wb_str(wb, sh.name_lo, sh.name_n) == sh_part {
											wb.has_autofilter = true
											break
										}
									}
								}
							} else {
								wb.has_autofilter = true
							}
						}
					}
				} else if loc == "table" && cur_depth == ss_depth + 1 {
					idx := table_idx
					table_idx += 1
					found_tables^ = table_idx
					if all_sheets || idx == target_idx {
						nm, is_hidden := ods_parse_table_attrs(xml_attrs(&xr), &styles.hidden_sheets, &scratch) or_return
						sheet_state := Sheet_State.Hidden if is_hidden else Sheet_State.Visible
						if skip_hidden_sheets && sheet_state != .Visible {
							continue
						}
						nlo, nn := wb_intern(wb, nm, budget) or_return
						idx_buf: [24]u8
						idx_k := spell.put_i64(raw_data(idx_buf[:]), i64(idx))
						tlo, tn := wb_intern(wb, string(idx_buf[:idx_k]), budget) or_return
						ps := Parsed_Sheet{
							name_lo      = nlo,
							name_n       = nn,
							target_lo    = tlo,
							target_n     = tn,
							col_offset   = extra.bounds.col_offset if extra.has_bounds else 0,
							col_limit    = extra.bounds.col_limit if extra.has_bounds else 0,
							row_lo_bound = extra.bounds.row_lo if extra.has_bounds else 0,
							row_hi_bound = extra.bounds.row_hi if extra.has_bounds else 0,
							rows         = make([dynamic]Parsed_Row, allocator),
							cells        = make([dynamic]Cell, allocator),
							hidden_cols  = make([dynamic]u32, allocator),
							col_map      = make([dynamic]u32, allocator),
							formulas     = make([dynamic]Parsed_Formula, allocator),
							comments     = make([dynamic]Parsed_Comment, allocator),
							merges       = make([dynamic]Parsed_Merge, allocator),
							links        = make([dynamic]Parsed_Link, allocator),
							state        = sheet_state,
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
						lo_c := col_cursor
						hi_c := end_col
						if ps.col_offset > 0 || ps.col_limit > 0 {
							b_lo := u64(ps.col_offset)
							b_hi := min(b_lo + u64(ps.col_limit), cap_cols) if ps.col_limit > 0 else cap_cols
							lo_c = max(lo_c, b_lo)
							hi_c = min(hi_c, b_hi)
						}
						for cidx in lo_c ..< hi_c {
							if u64(len(ps.hidden_cols)) >= cap_cols {
								return false, tape.Exceeded{at = 0, kind = .Memory}
							}
							append(&ps.hidden_cols, u32(cidx) - ps.col_offset) or_return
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
					ps := &wb.sheets[cur_sheet_idx]
					eff_start := row_start
					eff_rep := rep
					in_row_bounds := true
					if extra.has_bounds {
						eff_start, eff_rep, in_row_bounds = ods_row_bounds_clip(&extra.bounds, row_start, next_row_num, rep)
					}
					if tok.self_closing {
						if in_row_bounds {
							if len(ps.rows) > 0 || no_header {
								pending_blanks_push(&pending_blanks, u64(len(ps.rows)), eff_start, eff_rep, rhidden, ps.max_cols, no_header, node_cell_cap, total_cells, budget) or_return
							} else if rhidden {
								wb.has_hidden_blanks = true
							}
						}
					} else {
						in_row = true
						row_depth = xr.depth
						row_rep = eff_rep if in_row_bounds else 0
						cur_row_num = eff_start
						cur_row_hidden = rhidden
						pending_empty_cols = 0
						clear(&row_cells)
						clear(&row_formulas)
						clear(&row_comments)
						clear(&row_merges)
						clear(&extra.row_links)
					}
				} else if loc == "named-range" || loc == "named-expression" {
					saw_named_exprs = true
				}
				continue
			}

			if !in_cell {
				is_cov := loc == "covered-table-cell"
				if loc == "table-cell" || is_cov {
					ca := ods_read_cell_attrs(xml_attrs(&xr), is_cov, &scratch, &val_attr_buf, &formula_buf) or_return
					c_start := u64(len(row_cells)) + pending_empty_cols
					in_bounds := true
					if extra.has_bounds {
						in_bounds = ods_cell_in_bounds(&extra.bounds, row_rep, c_start, ca.rep)
					}
					if in_bounds {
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
					}
					if tok.self_closing {
						cell := Cell{kind = .Empty}
						if in_bounds && !is_cov {
							cell = ods_finish_cell(wb, ca.vtype, ca.val_attr_raw, ca.has_val_attr, "", false, budget) or_return
							if ca.has_formula && cell.kind == .Empty {
								wb.has_missing_cached_formulas = true
							}
						}
						if !extra.has_bounds || row_rep > 0 {
							ods_append_cell(&row_cells, &pending_empty_cols, cell, ca.rep, node_cell_cap, total_cells, budget) or_return
						}
					} else {
						in_cell = true
						cell_is_covered = is_cov || !in_bounds
						cell_has_formula = ca.has_formula && in_bounds && !is_cov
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
				} else {
					if !has_val_attr {
						ods_cell_text_start(&cell_text, &xr, tok, loc, cell_depth, &scratch, &text_expanded, mem_limit, budget) or_return
					}
					if len(loc) == 1 && loc[0] == 'a' && !extra.cell_has_link {
						record_ods_link(xml_attrs(&xr), extra, &scratch) or_return
					}
				}
			}

		case .End_Elem:
			ods_style_end(styles, xr.depth) or_return
			if in_annot {
				if annot_text.in_p && xr.depth < annot_text.p_depth {
					annot_text.in_p = false
				}
				if xr.depth < annot_depth {
					in_annot = false
					astr := ods_cell_text_str(&annot_text)
					if !cell_is_covered && len(astr) > 0 && cell_col_start < u64(MAX_SHEET_COLS) {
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
					if cell_has_formula && cell.kind == .Empty {
						wb.has_missing_cached_formulas = true
					}
					if extra.cell_has_link {
						commit_ods_link(wb, extra, cell_col_start, cell_rep, budget) or_return
					}
				}
				if !extra.has_bounds || row_rep > 0 {
					ods_append_cell(&row_cells, &pending_empty_cols, cell, cell_rep, node_cell_cap, total_cells, budget) or_return
				}
			}
			if in_row && xr.depth < row_depth {
				in_row = false
				if !extra.has_bounds || row_rep > 0 {
					ps := &wb.sheets[cur_sheet_idx]
					ods_flush_row(
						ps, row_cells[:], row_rep, &pending_blanks, no_header, node_cell_cap, mem_limit,
						&total_cells, budget, steps, step_limit, cur_row_num, cur_row_hidden, wb,
						row_formulas[:], row_comments[:], row_merges[:], extra.row_links[:],
					) or_return
				}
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
