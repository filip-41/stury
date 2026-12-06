package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Office Open XML (`.xlsx`) workbook parser:
// validates `[Content_Types].xml`, resolves `xl/workbook.xml` + `xl/_rels/workbook.xml.rels`,
// loads optional `xl/sharedStrings.xml`, and parses selected worksheet XML(s) into `Parsed_Workbook`.

@(private)
Xlsx_Sheet_Ref :: struct {
	name:   string,
	rel_id: string,
	target: string,
}

@(private)
Xlsx_Rel :: struct {
	id:     string,
	target: string,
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

	z := zip_open(src, opts.budget, allocator) or_return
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
	wb_tol := xlsx_parse_workbook_xml(wb_bytes, &refs, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	if wb_tol { wb.tolerated = true }

	// 3. Parse `xl/_rels/workbook.xml.rels` and resolve sheet target paths.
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

	for &ref in refs {
		found := false
		for rel in rels {
			if rel.id == ref.rel_id {
				resolved, rok := xlsx_resolve_target(rel.target, allocator)
				if !rok {
					return fault_at(0, .Bad_Workbook)
				}
				ref.target = resolved
				found = true
				break
			}
		}
		if !found {
			return fault_at(0, .Bad_Workbook)
		}
	}

	// 4. Determine which sheets to read.
	selected := make([dynamic]int, allocator)
	defer delete(selected)
	if sopts.all_sheets {
		for i in 0 ..< len(refs) {
			append(&selected, i) or_return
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
		idx, ok := select_sheet_index(names, sopts.sheet)
		if !ok {
			return fault_at(0, .Sheet_Not_Found)
		}
		append(&selected, idx) or_return
	}

	// 5. Load optional `xl/sharedStrings.xml`.
	ss := Shared_Strings{
		bytes     = make([dynamic]u8, allocator),
		spans     = make([dynamic]Str_Span, allocator),
		allocator = allocator,
	}
	defer shared_strings_destroy(&ss)
	if ss_entry, has_ss := zip_find(&z, "xl/sharedStrings.xml"); has_ss {
		ss_bytes := zip_extract(&z, ss_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return
		ss_tol := xlsx_parse_shared_strings(ss_bytes, &ss, opts.budget, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
		ss.present = true
		if ss_tol { wb.tolerated = true }
	}

	// 6. Parse each selected worksheet XML.
	total_cells := u64(0)
	for si in selected {
		ref := refs[si]
		ws_entry, has_ws := zip_find(&z, ref.target)
		if !has_ws {
			return fault_at(0, .Bad_Workbook)
		}
		ws_bytes := zip_extract(&z, ws_entry, &entry_buf, opts.budget, &inflated_total, allocator) or_return

		nlo, nn := wb_intern(wb, ref.name, opts.budget) or_return
		ps := Parsed_Sheet{
			name_lo = nlo,
			name_n  = nn,
			rows    = make([dynamic]Parsed_Row, allocator),
			cells   = make([dynamic]Cell, allocator),
		}
		if _, aerr := append(&wb.sheets, ps); aerr != nil {
			delete(ps.rows)
			delete(ps.cells)
			return aerr
		}
		sheet_ptr := &wb.sheets[len(wb.sheets) - 1]
		ws_tol := xlsx_parse_worksheet(
			ws_bytes,
			&ss,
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
	}
	return nil
}

@(private = "file", require_results)
xlsx_parse_workbook_xml :: proc(
	xml_bytes: []u8,
	refs: ^[dynamic]Xlsx_Sheet_Ref,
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

	saw_workbook := false
	in_sheets := false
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
			if !saw_workbook && len(xr.stack) <= 1 {
				if loc != "workbook" {
					return false, fault_at(0, .Bad_Workbook)
				}
				saw_workbook = true
			} else if loc == "sheets" && !tok.self_closing {
				in_sheets = true
			} else if in_sheets && loc == "sheet" {
				name_attr, has_name := xml_find_attr(xr.attrs[:], "name")
				if !has_name {
					return false, fault_at(0, .Bad_Workbook)
				}
				rid_attr, has_rid := xml_find_attr(xr.attrs[:], "r:id")
				if !has_rid {
					// Accept any namespace-prefixed `:id` attribute (excluding `sheetId`).
					for a in xr.attrs {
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
				if _, aerr := append(refs, Xlsx_Sheet_Ref{name = name_copy, rel_id = rid_copy}); aerr != nil {
					delete(name_copy, allocator)
					delete(rid_copy, allocator)
					return false, aerr
				}
			}
		case .End_Elem:
			if xml_local_name(tok.name) == "sheets" {
				in_sheets = false
			}
		}
	}
}

@(private = "file", require_results)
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
			id_attr, has_id := xml_find_attr(xr.attrs[:], "Id")
			tgt_attr, has_tgt := xml_find_attr(xr.attrs[:], "Target")
			if !has_id || !has_tgt {
				continue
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
			if _, aerr := append(rels, Xlsx_Rel{id = id_copy, target = tgt_copy}); aerr != nil {
				delete(id_copy, allocator)
				delete(tgt_copy, allocator)
				return false, aerr
			}
		}
	}
}

// Resolves a relationship target relative to `xl/` and normalizes `/` + `..` segments.
@(private = "file", require_results)
xlsx_resolve_target :: proc(raw_target: string, allocator: runtime.Allocator) -> (resolved: string, ok: bool) {
	if len(raw_target) == 0 {
		return "", false
	}
	parts := make([dynamic]string, allocator)
	defer delete(parts)

	t := raw_target
	is_abs := t[0] == '/' || t[0] == '\\'
	if !is_abs {
		if _, aerr := append(&parts, "xl"); aerr != nil { return "", false }
	}
	i := 0
	for i < len(t) {
		for i < len(t) && (t[i] == '/' || t[i] == '\\') {
			i += 1
		}
		if i >= len(t) {
			break
		}
		start := i
		for i < len(t) && t[i] != '/' && t[i] != '\\' {
			i += 1
		}
		seg := t[start:i]
		if seg == "." {
			continue
		}
		if seg == ".." {
			if len(parts) == 0 {
				return "", false
			}
			pop(&parts)
			continue
		}
		if _, aerr := append(&parts, seg); aerr != nil { return "", false }
	}
	if len(parts) == 0 {
		return "", false
	}
	total := len(parts) - 1
	for p in parts {
		total += len(p)
	}
	out, aerr := make([]u8, total, allocator)
	if aerr != nil { return "", false }
	w := 0
	for p, pi in parts {
		if pi > 0 {
			out[w] = '/'
			w += 1
		}
		copy(out[w:], p)
		w += len(p)
	}
	return string(out), true
}

@(private = "file", require_results)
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
	in_t := false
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
			if loc == "si" {
				si_start = u32(len(ss.bytes))
				if tok.self_closing {
					append(&ss.spans, Str_Span{lo = si_start, n = 0}) or_return
				} else {
					in_si = true
				}
			} else if in_si {
				if loc == "rPh" && !tok.self_closing {
					phonetic_depth += 1
				} else if phonetic_depth == 0 && loc == "t" && !tok.self_closing {
					in_t = true
				}
			}
		case .End_Elem:
			loc := xml_local_name(tok.name)
			if loc == "si" && in_si {
				in_si = false
				in_t = false
				phonetic_depth = 0
				n := u32(len(ss.bytes)) - si_start
				append(&ss.spans, Str_Span{lo = si_start, n = n}) or_return
			} else if in_si {
				if loc == "rPh" && phonetic_depth > 0 {
					phonetic_depth -= 1
				} else if loc == "t" {
					in_t = false
				}
			}
		case .Text:
			if in_si && in_t && phonetic_depth == 0 {
				if u64(len(ss.bytes)) + u64(len(tok.text)) > mem_limit || u64(len(ss.bytes)) + u64(len(tok.text)) > u64(max(u32)) {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&ss.bytes, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}

@(private = "file")
xlsx_valid_cell_type :: proc "contextless" (t: string) -> bool {
	switch t {
	case "", "n", "s", "inlineStr", "str", "e", "d", "b":
		return true
	}
	return false
}

@(private = "file", require_results)
xlsx_parse_worksheet :: proc(
	xml_bytes: []u8,
	ss: ^Shared_Strings,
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

	saw_worksheet := false
	in_sheet_data := false
	in_row := false
	in_cell := false
	in_v := false
	in_is := false
	in_is_t := false
	is_phonetic := 0
	saw_v := false
	saw_is := false
	pending_empty_rows := u64(0)

	cell_col := 0
	next_col := 0
	cell_type := ""
	cell_type_buf := make([dynamic]u8, allocator)
	defer delete(cell_type_buf)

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
			loc := xml_local_name(tok.name)
			if !saw_worksheet {
				if len(xr.stack) <= 1 {
					if loc != "worksheet" {
						return false, fault_at(0, .Bad_Workbook)
					}
					saw_worksheet = true
				}
				continue
			}
			if !in_sheet_data {
				if loc == "sheetData" && !tok.self_closing {
					in_sheet_data = true
					pending_empty_rows = 0
				}
				continue
			}
			if !in_row {
				if loc == "row" {
					if tok.self_closing {
						if len(ps.rows) > 0 || no_header {
							pending_empty_rows += 1
						}
					} else {
						in_row = true
						clear(&row_cells)
						next_col = 0
					}
				}
				continue
			}
			if !in_cell {
				if loc == "c" {
					col := next_col
					if r_attr, has_r := xml_find_attr(xr.attrs[:], "r"); has_r {
						rs := xml_attr_value(r_attr, &scratch) or_return
						parsed_col, rok := parse_col_ref(rs)
						if !rok {
							return false, fault_at(0, .Bad_Cell)
						}
						col = parsed_col
					} else if col >= MAX_SHEET_COLS {
						return false, tape.Exceeded{at = 0, kind = .Memory}
					}
					next_col = col + 1

					clear(&cell_type_buf)
					if t_attr, has_t := xml_find_attr(xr.attrs[:], "t"); has_t {
						ts := xml_attr_value(t_attr, &scratch) or_return
						append(&cell_type_buf, ..transmute([]u8)ts) or_return
					}
					cell_type = string(cell_type_buf[:])
					if !xlsx_valid_cell_type(cell_type) {
						return false, fault_at(0, .Bad_Cell)
					}
					cell_col = col
					clear(&v_buf)
					clear(&is_buf)
					saw_v = false
					saw_is = false
					in_v = false
					in_is = false
					in_is_t = false
					is_phonetic = 0
					if !tok.self_closing {
						in_cell = true
					}
				}
				continue
			}
			// Inside `<c>`.
			if loc == "v" {
				saw_v = true
				if !tok.self_closing {
					in_v = true
				}
			} else if loc == "is" {
				saw_is = true
				if !tok.self_closing {
					in_is = true
				}
			} else if in_is {
				if loc == "rPh" && !tok.self_closing {
					is_phonetic += 1
				} else if is_phonetic == 0 && loc == "t" && !tok.self_closing {
					in_is_t = true
				}
			}

		case .End_Elem:
			loc := xml_local_name(tok.name)
			if in_cell {
				if loc == "c" {
					in_cell = false
					in_v = false
					in_is = false
					in_is_t = false
					is_phonetic = 0
					cell := xlsx_finish_cell(wb, ss, cell_type, string(v_buf[:]), string(is_buf[:]), saw_v, saw_is, budget) or_return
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
				} else if loc == "v" {
					in_v = false
				} else if loc == "is" {
					in_is = false
					in_is_t = false
					is_phonetic = 0
				} else if in_is && loc == "rPh" && is_phonetic > 0 {
					is_phonetic -= 1
				} else if in_is && loc == "t" {
					in_is_t = false
				}
			} else if in_row && loc == "row" {
				in_row = false
				// Trim trailing empty cells.
				trim_n := len(row_cells)
				for trim_n > 0 && row_cells[trim_n - 1].kind == .Empty {
					trim_n -= 1
				}
				if trim_n == 0 {
					if len(ps.rows) > 0 || no_header {
						pending_empty_rows += 1
					}
				} else {
					if pending_empty_rows > 0 {
						if pending_empty_rows > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + pending_empty_rows >= u64(MAX_SHEET_ROWS) {
							return false, tape.Exceeded{at = 0, kind = .Nodes}
						}
						eff_cols := u64(1) if no_header else max(u64(ps.max_cols), u64(trim_n), u64(1))
						if total_cells^ > node_cell_cap || pending_empty_rows > (node_cell_cap - total_cells^) / eff_cols {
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
						total_cells^ += pending_empty_rows * eff_cols
						pending_empty_rows = 0
					}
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
			} else if in_sheet_data && loc == "sheetData" {
				in_sheet_data = false
				pending_empty_rows = 0
			}

		case .Text:
			if in_cell {
				if in_v {
					xml_unescape_append(&v_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
				} else if in_is && in_is_t && is_phonetic == 0 {
					xml_unescape_append(&is_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
				}
			}
		}
	}
}

@(private = "file", require_results)
xlsx_finish_cell :: proc(
	wb: ^Parsed_Workbook,
	ss: ^Shared_Strings,
	cell_type: string,
	v_text: string,
	is_text: string,
	saw_v: bool,
	saw_is: bool,
	budget: tape.Budget,
) -> (cell: Cell, err: tape.Error) {
	switch cell_type {
	case "", "n":
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		c, ok := parse_sheet_number(v_text)
		if !ok {
			return {}, fault_at(0, .Bad_Cell)
		}
		return c, nil

	case "s":
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		if !ss.present {
			return {}, fault_at(0, .Bad_Shared_String)
		}
		idx, ok := parse_nonneg_int(v_text)
		if !ok || idx < 0 || idx >= len(ss.spans) {
			return {}, fault_at(0, .Bad_Shared_String)
		}
		sp := ss.spans[idx]
		s := string(ss.bytes[sp.lo:][:sp.n])
		lo, n := wb_intern(wb, s, budget) or_return
		return {kind = .String, lo = lo, n = n}, nil

	case "inlineStr":
		if !saw_is {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, is_text, budget) or_return
		return {kind = .String, lo = lo, n = n}, nil

	case "str", "e", "d":
		if !saw_v {
			return {kind = .Empty}, nil
		}
		lo, n := wb_intern(wb, v_text, budget) or_return
		return {kind = .String, lo = lo, n = n}, nil

	case "b":
		if !saw_v || len(v_text) == 0 {
			return {kind = .Empty}, nil
		}
		if v_text == "1" || v_text == "true" || v_text == "TRUE" {
			return {kind = .Bool, b = true}, nil
		}
		if v_text == "0" || v_text == "false" || v_text == "FALSE" {
			return {kind = .Bool, b = false}, nil
		}
		return {}, fault_at(0, .Bad_Cell)
	}
	return {}, fault_at(0, .Bad_Cell)
}

@(private)
parse_nonneg_int :: proc "contextless" (s: string) -> (val: int, ok: bool) {
	if len(s) == 0 {
		return 0, false
	}
	acc := 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := int(c - '0')
		if acc > (max(int) - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	return acc, true
}
