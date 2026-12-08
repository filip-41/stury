package sheet

import "base:runtime"
import "core:strings"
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
	id:                string,
	target:            string,
	is_shared_strings: bool,
	is_styles:         bool,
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
	date_1904 := false
	wb_tol := xlsx_parse_workbook_xml(wb_bytes, &refs, &date_1904, max_depth, lax_utf8, &steps, step_limit, allocator) or_return
	if wb_tol { wb.tolerated = true }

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
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	saw_workbook := false
	in_sheets := false
	sheets_depth := 0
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
			if in_sheets && xr.depth < sheets_depth {
				in_sheets = false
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
			if type_attr, has_type := xml_find_attr(attrs, "Type"); has_type {
				ts := xml_attr_value(type_attr, &scratch) or_return
				is_ss = strings.has_suffix(ts, "/sharedStrings")
				is_st = strings.has_suffix(ts, "/styles")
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
			if _, aerr := append(rels, Xlsx_Rel{id = id_copy, target = tgt_copy, is_shared_strings = is_ss, is_styles = is_st}); aerr != nil {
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
	if len(raw_target) == 0 {
		return "", fault_at(0, .Bad_Workbook)
	}
	parts := make([dynamic]string, allocator)
	defer delete(parts)

	t := raw_target
	is_abs := t[0] == '/' || t[0] == '\\'
	if !is_abs {
		append(&parts, "xl") or_return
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
				return "", fault_at(0, .Bad_Workbook)
			}
			pop(&parts)
			continue
		}
		append(&parts, seg) or_return
	}
	if len(parts) == 0 {
		return "", fault_at(0, .Bad_Workbook)
	}
	total := len(parts) - 1
	for p in parts {
		total += len(p)
	}
	out, aerr := make([]u8, total, allocator)
	if aerr != nil {
		return "", aerr
	}
	w := 0
	for p, pi in parts {
		if pi > 0 {
			out[w] = '/'
			w += 1
		}
		copy(out[w:], p)
		w += len(p)
	}
	return string(out), nil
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
