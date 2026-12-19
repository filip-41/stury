package sheet

import "base:runtime"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Rich OOXML structure parsers: workbook metadata (`<definedNames>`, `<calcPr>`, macro/calcChain/pivotCache rels),
// worksheet rels, Excel Tables (`xl/tables/table*.xml`), legacy + threaded comments, A1 range parsing,
// and relative A1 reference translation for shared-formula slave cells.

@(private)
Xlsx_Defined_Name :: struct {
	name:           string,
	value:          string,
	local_sheet_id: int, // -1 for workbook scope
}

@(private)
Xlsx_Workbook_Meta :: struct {
	date_1904:         bool,
	full_calc_on_load: bool,
	defined_names:     [dynamic]Xlsx_Defined_Name,
	allocator:         runtime.Allocator,
}

@(private)
xlsx_workbook_meta_init :: proc(m: ^Xlsx_Workbook_Meta, allocator: runtime.Allocator) {
	m^ = {
		defined_names = make([dynamic]Xlsx_Defined_Name, allocator),
		allocator     = allocator,
	}
}

@(private)
xlsx_workbook_meta_destroy :: proc(m: ^Xlsx_Workbook_Meta) {
	if m == nil {
		return
	}
	a := m.allocator
	for dn in m.defined_names {
		delete(dn.name, a)
		delete(dn.value, a)
	}
	delete(m.defined_names)
	m^ = {}
}

@(private)
Xlsx_Sheet_Rel_Kind :: enum u8 {
	Other,
	Table,
	Comments,
	Threaded_Comments,
	Drawing,
	Vml_Drawing,
	Pivot_Table,
	Hyperlink,
}

@(private)
Xlsx_Sheet_Rel :: struct {
	id:     string,
	target: string,
	kind:   Xlsx_Sheet_Rel_Kind,
}

@(private)
Xlsx_Table_Def :: struct {
	name:             string,
	display_name:     string,
	ref:              string,
	target:           string,
	col_lo:           int,
	col_hi:           int,
	row_lo:           u32,
	row_hi:           u32,
	header_row_count: int,
	totals_row_count: int,
	columns:          [dynamic]string,
	allocator:        runtime.Allocator,
}

@(private)
xlsx_table_def_destroy :: proc(td: ^Xlsx_Table_Def) {
	if td == nil {
		return
	}
	a := td.allocator
	delete(td.name, a)
	delete(td.display_name, a)
	delete(td.ref, a)
	delete(td.target, a)
	for c in td.columns {
		delete(c, a)
	}
	delete(td.columns)
	td^ = {}
}

@(private)
Xlsx_Comment_Item :: struct {
	col:  int,
	row:  u32,
	text: string,
}

@(private)
xlsx_dir_of :: proc "contextless" (part_path: string) -> string {
	for i := len(part_path) - 1; i >= 0; i -= 1 {
		if part_path[i] == '/' {
			return part_path[:i]
		}
	}
	return ""
}

// Returns the OPC relationships part path for `part_path`, e.g.
// `"xl/worksheets/sheet1.xml"` -> `"xl/worksheets/_rels/sheet1.xml.rels"`.
@(private, require_results)
xlsx_rels_path_for :: proc(part_path: string, allocator: runtime.Allocator) -> (path: string, err: runtime.Allocator_Error) {
	dir := xlsx_dir_of(part_path)
	base := part_path[len(dir) + 1:] if len(dir) > 0 else part_path
	if len(dir) > 0 {
		return strings.concatenate({dir, "/_rels/", base, ".rels"}, allocator)
	}
	return strings.concatenate({"_rels/", base, ".rels"}, allocator)
}

// Resolves a relationship target relative to `base_dir` (e.g. `"xl"` or `"xl/worksheets"`)
// and normalizes `/`, `\`, `.`, and `..` segments.
@(private, require_results)
xlsx_resolve_rel_target :: proc(base_dir: string, raw_target: string, allocator: runtime.Allocator) -> (resolved: string, err: tape.Error) {
	if len(raw_target) == 0 {
		return "", fault_at(0, .Bad_Workbook)
	}
	parts := make([dynamic]string, allocator)
	defer delete(parts)

	t := raw_target
	is_abs := t[0] == '/' || t[0] == '\\'
	if !is_abs && len(base_dir) > 0 {
		bi := 0
		for bi < len(base_dir) {
			for bi < len(base_dir) && (base_dir[bi] == '/' || base_dir[bi] == '\\') {
				bi += 1
			}
			if bi >= len(base_dir) {
				break
			}
			bs := bi
			for bi < len(base_dir) && base_dir[bi] != '/' && base_dir[bi] != '\\' {
				bi += 1
			}
			append(&parts, base_dir[bs:bi]) or_return
		}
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

// Parses an A1 cell reference with optional `$` absolute anchors (`A1`, `$A1`, `A$1`, `$AA$123`).
@(private)
parse_a1_ref_abs :: proc "contextless" (s: string) -> (col: int, row: u32, col_abs, row_abs, ok: bool) #no_bounds_check {
	n := len(s)
	if n < 2 {
		return 0, 0, false, false, false
	}
	i := 0
	if s[i] == '$' {
		col_abs = true
		i += 1
	}
	col_start := i
	acc := 0
	for i < n {
		c := s[i]
		if c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		if c < 'A' || c > 'Z' {
			break
		}
		if i - col_start >= 3 {
			return 0, 0, false, false, false
		}
		acc = acc * 26 + int(c - 'A' + 1)
		i += 1
	}
	if i == col_start || i >= n {
		return 0, 0, false, false, false
	}
	if s[i] == '$' {
		row_abs = true
		i += 1
	}
	if i >= n {
		return 0, 0, false, false, false
	}
	racc := u64(0)
	for j in i ..< n {
		c := s[j]
		if c < '0' || c > '9' {
			return 0, 0, false, false, false
		}
		d := u64(c - '0')
		if racc > u64(MAX_SHEET_ROWS) {
			return 0, 0, false, false, false
		}
		racc = racc * 10 + d
	}
	if racc < 1 || racc > u64(MAX_SHEET_ROWS) {
		return 0, 0, false, false, false
	}
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS {
		return 0, 0, false, false, false
	}
	return col, u32(racc), col_abs, row_abs, true
}

@(private = "file")
parse_a1_col_only :: proc "contextless" (s: string) -> (col: int, ok: bool) {
	n := len(s)
	if n == 0 { return 0, false }
	i := 0
	if s[i] == '$' {
		i += 1
		if i >= n { return 0, false }
	}
	col_start := i
	acc := 0
	for i < n {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			acc = acc * 26 + int(c - 'A' + 1)
		} else if c >= 'a' && c <= 'z' {
			acc = acc * 26 + int(c - 'a' + 1)
		} else {
			return 0, false
		}
		i += 1
		if i - col_start > 3 { return 0, false }
	}
	if i == col_start { return 0, false }
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS { return 0, false }
	return col, true
}

@(private = "file")
parse_a1_row_only :: proc "contextless" (s: string) -> (row: u32, ok: bool) {
	n := len(s)
	if n == 0 { return 0, false }
	i := 0
	if s[i] == '$' {
		i += 1
		if i >= n { return 0, false }
	}
	racc := u64(0)
	for i < n {
		c := s[i]
		if c < '0' || c > '9' { return 0, false }
		if racc > u64(MAX_SHEET_ROWS) { return 0, false }
		racc = racc * 10 + u64(c - '0')
		i += 1
	}
	if racc < 1 || racc > u64(MAX_SHEET_ROWS) { return 0, false }
	return u32(racc), true
}

// Parses the cell/col/row bounds portion (after any sheet prefix) of an A1 range.
// When `allow_open` is true, also accepts whole-column (`A:D`), whole-row (`2:100`),
// and open-ended bottom (`A2:D`) ranges (`col_hi = -1` = unbounded columns, `row_hi = 0` = unbounded rows).
@(private)
parse_a1_bounds :: proc "contextless" (
	rest: string,
	allow_open := false,
) -> (col_lo, col_hi: int, row_lo, row_hi: u32, ok: bool) {
	colon := strings.index_byte(rest, ':')
	if colon < 0 {
		c, r, _, _, cok := parse_a1_ref_abs(rest)
		if !cok { return 0, 0, 0, 0, false }
		return c, c, r, r, true
	}
	lhs := rest[:colon]
	rhs := rest[colon + 1:]
	if c1, r1, _, _, ok1 := parse_a1_ref_abs(lhs); ok1 {
		if c2, r2, _, _, ok2 := parse_a1_ref_abs(rhs); ok2 {
			return min(c1, c2), max(c1, c2), min(r1, r2), max(r1, r2), true
		}
		if allow_open {
			if c2, ok2 := parse_a1_col_only(rhs); ok2 {
				return min(c1, c2), max(c1, c2), r1, 0, true
			}
		}
		return 0, 0, 0, 0, false
	}
	if !allow_open {
		return 0, 0, 0, 0, false
	}
	if c1, ok1 := parse_a1_col_only(lhs); ok1 {
		if c2, ok2 := parse_a1_col_only(rhs); ok2 {
			return min(c1, c2), max(c1, c2), 1, 0, true
		}
		return 0, 0, 0, 0, false
	}
	if r1, ok1 := parse_a1_row_only(lhs); ok1 {
		if r2, ok2 := parse_a1_row_only(rhs); ok2 {
			return 0, -1, min(r1, r2), max(r1, r2), true
		}
	}
	return 0, 0, 0, 0, false
}

// Parses an A1 range selector: `[Sheet!|'Sheet ''Name''!' ] $A$1 [:$Z$99]`.
// When `allow_open` is true, strips an optional leading `=` and accepts open-ended
// whole-column (`A:D`), whole-row (`2:100`), and bottom-open (`A2:D`) ranges
// (signaling unbounded columns with `col_hi = -1` and unbounded rows with `row_hi = 0`).
// When a quoted sheet name contains `''`, unescapes into `sheet_buf` if non-nil.
@(private)
parse_a1_range :: proc(
	raw: string,
	sheet_buf: ^[dynamic]u8 = nil,
	allow_open := false,
) -> (sheet_name: string, has_sheet: bool, col_lo, col_hi: int, row_lo, row_hi: u32, ok: bool) {
	s := strings.trim_space(raw)
	if allow_open && len(s) > 0 && s[0] == '=' {
		s = strings.trim_space(s[1:])
	}
	if len(s) == 0 {
		return "", false, 0, 0, 0, 0, false
	}

	// Optional sheet prefix before `!`.
	rest := s
	if s[0] == '\'' {
		i := 1
		has_escaped := false
		found_end := false
		for i < len(s) {
			if s[i] == '\'' {
				if i + 1 < len(s) && s[i + 1] == '\'' {
					has_escaped = true
					i += 2
					continue
				}
				found_end = true
				break
			}
			i += 1
		}
		if !found_end || i + 1 >= len(s) || s[i + 1] != '!' {
			return "", false, 0, 0, 0, 0, false
		}
		inner := s[1:i]
		if has_escaped && sheet_buf != nil {
			clear(sheet_buf)
			k := 0
			for k < len(inner) {
				if inner[k] == '\'' && k + 1 < len(inner) && inner[k + 1] == '\'' {
					if _, aerr := append(sheet_buf, '\''); aerr != nil {
						return "", false, 0, 0, 0, 0, false
					}
					k += 2
				} else {
					if _, aerr := append(sheet_buf, inner[k]); aerr != nil {
						return "", false, 0, 0, 0, 0, false
					}
					k += 1
				}
			}
			sheet_name = string(sheet_buf[:])
		} else {
			sheet_name = inner
		}
		has_sheet = true
		rest = s[i + 2:]
	} else {
		bang := strings.index_byte(s, '!')
		if bang >= 0 {
			sheet_name = s[:bang]
			if len(sheet_name) == 0 {
				return "", false, 0, 0, 0, 0, false
			}
			has_sheet = true
			rest = s[bang + 1:]
		}
	}

	clo, chi, rlo, rhi, bok := parse_a1_bounds(rest, allow_open)
	if !bok {
		return "", false, 0, 0, 0, 0, false
	}
	return sheet_name, has_sheet, clo, chi, rlo, rhi, true
}

// Reports whether `raw` is a syntactically valid Excel A1 range selector
// (including open-ended `A:D`, `2:100`, `A2:D`, and optional sheet prefix).
is_valid_a1_range :: proc(raw: string) -> bool {
	_, _, _, _, _, _, ok := parse_a1_range(raw, nil, allow_open = true)
	return ok
}

@(private = "file")
is_formula_ident_byte :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '.'
}

// Translates relative A1 cell references in `master` by `(dcol, drow)` into `dst`.
// Preserves string literals (`"..."`), quoted sheet names (`'...'`), structured table references
// (`[...]`), `$`-anchored coordinates, and function names (`LOG10(`). Emits `#REF!` if a shifted
// coordinate falls outside Excel's grid (`A1:XFD1048576`).
@(private, require_results)
translate_shared_formula :: proc(
	master: string,
	dcol: int,
	drow: int,
	dst: ^[dynamic]u8,
) -> runtime.Allocator_Error {
	clear(dst)
	if dcol == 0 && drow == 0 {
		append(dst, ..transmute([]u8)master) or_return
		return nil
	}
	b := transmute([]u8)master
	n := len(b)
	i := 0
	for i < n {
		c := b[i]
		// Double-quoted string literal (`"..."` with `""` escape).
		if c == '"' {
			start := i
			i += 1
			for i < n {
				if b[i] == '"' {
					i += 1
					if i < n && b[i] == '"' {
						i += 1
						continue
					}
					break
				}
				i += 1
			}
			append(dst, ..b[start:i]) or_return
			continue
		}
		// Single-quoted sheet name (`'...'` with `''` escape).
		if c == '\'' {
			start := i
			i += 1
			for i < n {
				if b[i] == '\'' {
					i += 1
					if i < n && b[i] == '\'' {
						i += 1
						continue
					}
					break
				}
				i += 1
			}
			append(dst, ..b[start:i]) or_return
			continue
		}
		// Structured table reference `[...]` (may nest brackets).
		if c == '[' {
			start := i
			depth := 1
			i += 1
			for i < n && depth > 0 {
				if b[i] == '[' {
					depth += 1
				} else if b[i] == ']' {
					depth -= 1
				}
				i += 1
			}
			append(dst, ..b[start:i]) or_return
			continue
		}

		// Candidate A1 cell reference: starts with `$` or ASCII letter, not preceded by identifier byte.
		can_start := (c == '$' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) &&
			(i == 0 || !is_formula_ident_byte(b[i - 1]))
		if can_start {
			p := i
			if p < n && b[p] == '$' {
				p += 1
			}
			col_s := p
			for p < n && ((b[p] >= 'A' && b[p] <= 'Z') || (b[p] >= 'a' && b[p] <= 'z')) && p - col_s < 4 {
				p += 1
			}
			col_len := p - col_s
			if col_len >= 1 && col_len <= 3 {
				if p < n && b[p] == '$' {
					p += 1
				}
				row_s := p
				for p < n && b[p] >= '0' && b[p] <= '9' && p - row_s < 8 {
					p += 1
				}
				row_len := p - row_s
				if row_len >= 1 && row_len <= 7 {
					// Not a cell ref if followed by identifier char, `(`, or `!` (function or sheet name).
					next_ok := p == n || (!is_formula_ident_byte(b[p]) && b[p] != '(' && b[p] != '!')
					if next_ok {
						if col, row, col_abs, row_abs, rok := parse_a1_ref_abs(string(b[i:p])); rok {
							nc := col if col_abs else col + dcol
							nr := i64(row) if row_abs else i64(row) + i64(drow)
							if nc < 0 || nc >= MAX_SHEET_COLS || nr < 1 || nr > i64(MAX_SHEET_ROWS) {
								append(dst, ..transmute([]u8)string("#REF!")) or_return
							} else {
								if col_abs {
									append(dst, '$') or_return
								}
								cbuf: [8]u8
								letters := col_index_to_letters(nc, cbuf[:])
								append(dst, ..transmute([]u8)letters) or_return
								if row_abs {
									append(dst, '$') or_return
								}
								rbuf: [24]u8
								rn := spell.put_i64(raw_data(rbuf[:]), nr)
								append(dst, ..rbuf[:rn]) or_return
							}
							i = p
							continue
						}
					}
				}
			}
		}

		append(dst, c) or_return
		i += 1
	}
	return nil
}

// Translates relative cell references in an ODF formula (`[.B5]`, `[.B5:.D10]`, `[Sheet1.B5]`)
// or plain A1 formula by `(dcol, drow)` into `dst`.
@(private, require_results)
translate_ods_formula :: proc(
	formula: string,
	dcol: int,
	drow: int,
	dst: ^[dynamic]u8,
) -> runtime.Allocator_Error {
	clear(dst)
	if dcol == 0 && drow == 0 {
		append(dst, ..transmute([]u8)formula) or_return
		return nil
	}
	b := transmute([]u8)formula
	n := len(b)
	// If there are no `[` ODF bracketed references, translate as plain A1 formula.
	has_bracket := false
	for ch in b {
		if ch == '[' { has_bracket = true; break }
	}
	if !has_bracket {
		return translate_shared_formula(formula, dcol, drow, dst)
	}
	i := 0
	for i < n {
		c := b[i]
		if c == '"' {
			start := i
			i += 1
			for i < n {
				if b[i] == '"' {
					i += 1
					if i < n && b[i] == '"' { i += 1; continue }
					break
				}
				i += 1
			}
			append(dst, ..b[start:i]) or_return
			continue
		}
		if c == '[' {
			end := i + 1
			for end < n && b[end] != ']' {
				if b[end] == '\'' {
					end += 1
					for end < n {
						if b[end] == '\'' {
							end += 1
							if end < n && b[end] == '\'' { end += 1; continue }
							break
						}
						end += 1
					}
					continue
				}
				end += 1
			}
			if end < n && b[end] == ']' {
				append(dst, '[') or_return
				inner := b[i + 1:end]
				// Translate `.A1` tokens inside `[...]` (separated by `:`).
				j := 0
				for j < len(inner) {
					if inner[j] == '.' {
						append(dst, '.') or_return
						j += 1
						rs := j
						for j < len(inner) && inner[j] != ':' && inner[j] != ' ' {
							j += 1
						}
						tok := string(inner[rs:j])
						if col, row, col_abs, row_abs, rok := parse_a1_ref_abs(tok); rok {
							nc := col if col_abs else col + dcol
							nr := i64(row) if row_abs else i64(row) + i64(drow)
							if nc < 0 || nc >= MAX_SHEET_COLS || nr < 1 || nr > i64(MAX_SHEET_ROWS) {
								append(dst, ..transmute([]u8)string("#REF!")) or_return
							} else {
								if col_abs { append(dst, '$') or_return }
								cbuf: [8]u8
								letters := col_index_to_letters(nc, cbuf[:])
								append(dst, ..transmute([]u8)letters) or_return
								if row_abs { append(dst, '$') or_return }
								rbuf: [24]u8
								rn := spell.put_i64(raw_data(rbuf[:]), nr)
								append(dst, ..rbuf[:rn]) or_return
							}
						} else {
							append(dst, ..inner[rs:j]) or_return
						}
						continue
					}
					append(dst, inner[j]) or_return
					j += 1
				}
				append(dst, ']') or_return
				i = end + 1
				continue
			}
		}
		append(dst, c) or_return
		i += 1
	}
	return nil
}

// Computes the `(dcol, drow)` shift between a cell's source worksheet coordinate (from `doc.ext.sheet`)
// and its destination `(out_col, out_row)` during spreadsheet writing.
@(private)
sheet_cell_shift :: proc "contextless" (
	sm: ^tape.Sheet_Map_View,
	sheet_idx, ri, out_row, out_col: int,
) -> (dcol, drow: int) {
	if sm == nil || sheet_idx < 0 || sheet_idx >= len(sm.sheets) {
		return 0, 0
	}
	e := sm.sheets[sheet_idx]
	rnums := sm.row_nums[e.row_lo:][:e.row_n]
	if ri >= 0 && ri < len(rnums) {
		drow = out_row - int(rnums[ri])
	}
	cmap := sm.col_map[e.col_lo:][:e.col_n]
	if out_col >= 0 && out_col < len(cmap) {
		dcol = out_col - int(cmap[out_col])
	} else if e.col_offset > 0 {
		dcol = -int(e.col_offset)
	}
	return dcol, drow
}

// Parses a worksheet's `_rels/*.rels` XML to locate linked tables, comments, drawings, and pivot tables.
@(private, require_results)
xlsx_parse_sheet_rels_xml :: proc(
	xml_bytes: []u8,
	base_dir: string,
	rels: ^[dynamic]Xlsx_Sheet_Rel,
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
		if tok.kind == .Start_Elem && xml_tok_local(tok) == "Relationship" {
			attrs := xml_attrs(&xr)
			id_attr, has_id := xml_find_attr(attrs, "Id")
			tgt_attr, has_tgt := xml_find_attr(attrs, "Target")
			if !has_id || !has_tgt {
				continue
			}
			is_external := false
			if tm_attr, has_tm := xml_find_attr(attrs, "TargetMode"); has_tm {
				tm := xml_attr_value(tm_attr, &scratch) or_return
				is_external = spell.ascii_eq_fold(tm, "External")
			}
			kind := Xlsx_Sheet_Rel_Kind.Other
			if type_attr, has_type := xml_find_attr(attrs, "Type"); has_type {
				ts := xml_attr_value(type_attr, &scratch) or_return
				switch {
				case strings.has_suffix(ts, "/table"):
					kind = .Table
				case strings.has_suffix(ts, "/comments"):
					kind = .Comments
				case strings.has_suffix(ts, "/threadedComment"):
					kind = .Threaded_Comments
				case strings.has_suffix(ts, "/drawing"):
					kind = .Drawing
				case strings.has_suffix(ts, "/vmlDrawing"):
					kind = .Vml_Drawing
				case strings.has_suffix(ts, "/pivotTable"):
					kind = .Pivot_Table
				case strings.has_suffix(ts, "/hyperlink"):
					kind = .Hyperlink
				}
			}
			if kind == .Other || (is_external && kind != .Hyperlink) {
				continue
			}
			id_s := xml_attr_value(id_attr, &scratch) or_return
			id_copy := strings.clone(id_s, allocator) or_return
			tgt_s, terr := xml_attr_value(tgt_attr, &scratch)
			if terr != nil {
				delete(id_copy, allocator)
				return false, terr
			}
			resolved: string
			if kind == .Hyperlink {
				rcopy, cerr := strings.clone(tgt_s, allocator)
				if cerr != nil {
					delete(id_copy, allocator)
					return false, cerr
				}
				resolved = rcopy
			} else {
				rres, rerr := xlsx_resolve_rel_target(base_dir, tgt_s, allocator)
				if rerr != nil {
					delete(id_copy, allocator)
					if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae {
						return false, ae
					}
					continue
				}
				resolved = rres
			}
			if _, aerr := append(rels, Xlsx_Sheet_Rel{id = id_copy, target = resolved, kind = kind}); aerr != nil {
				delete(id_copy, allocator)
				delete(resolved, allocator)
				return false, aerr
			}
		}
	}
}

// Parses an Excel Table definition (`xl/tables/table*.xml`).
@(private, require_results)
xlsx_parse_table_xml :: proc(
	xml_bytes: []u8,
	target_path: string,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> (td: Xlsx_Table_Def, ok: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)

	td = Xlsx_Table_Def{
		header_row_count = 1,
		totals_row_count = 0,
		columns          = make([dynamic]string, allocator),
		allocator        = allocator,
	}
	defer if err != nil || !ok {
		xlsx_table_def_destroy(&td)
	}

	saw_table := false
	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			if !saw_table || len(td.ref) == 0 {
				return {}, false, nil
			}
			if len(td.target) == 0 && len(target_path) > 0 {
				td.target = strings.clone(target_path, allocator) or_return
			}
			return td, true, nil
		}
		if tok.kind != .Start_Elem {
			continue
		}
		loc := xml_tok_local(tok)
		if !saw_table && loc == "table" && xr.depth <= 1 {
			saw_table = true
			for a in xml_attrs(&xr) {
				switch a.name {
				case "name":
					v := xml_attr_value(a, &scratch) or_return
					delete(td.name, allocator)
					td.name = strings.clone(v, allocator) or_return
				case "displayName":
					v := xml_attr_value(a, &scratch) or_return
					delete(td.display_name, allocator)
					td.display_name = strings.clone(v, allocator) or_return
				case "ref":
					v := xml_attr_value(a, &scratch) or_return
					_, has_sh, clo, chi, rlo, rhi, rok := parse_a1_range(v)
					if rok && !has_sh {
						delete(td.ref, allocator)
						td.ref = strings.clone(v, allocator) or_return
						td.col_lo, td.col_hi = clo, chi
						td.row_lo, td.row_hi = rlo, rhi
					}
				case "headerRowCount":
					v := xml_attr_value(a, &scratch) or_return
					if n, nok := parse_uint_range(v, 0, 100); nok {
						td.header_row_count = int(n)
					}
				case "totalsRowCount":
					v := xml_attr_value(a, &scratch) or_return
					if n, nok := parse_uint_range(v, 0, 100); nok {
						td.totals_row_count = int(n)
					}
				}
			}
		} else if saw_table && loc == "tableColumn" {
			if nm_a, has_nm := xml_find_attr(xml_attrs(&xr), "name"); has_nm {
				v := xml_attr_value(nm_a, &scratch) or_return
				cp := strings.clone(v, allocator) or_return
				if _, aerr := append(&td.columns, cp); aerr != nil {
					delete(cp, allocator)
					return {}, false, aerr
				}
			}
		}
	}
}

// Parses legacy Excel cell notes (`xl/comments*.xml`) into `out`.
@(private, require_results)
xlsx_parse_comments_xml :: proc(
	xml_bytes: []u8,
	out: ^[dynamic]Xlsx_Comment_Item,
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
	txt_buf := make([dynamic]u8, allocator)
	defer delete(txt_buf)

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	in_comment := false
	comment_depth := 0
	in_text := false
	text_depth := 0
	in_t := false
	t_depth := 0
	cur_col := 0
	cur_row := u32(0)
	cur_valid := false

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !in_comment {
				if loc == "comment" && !tok.self_closing {
					in_comment = true
					comment_depth = xr.depth
					in_text = false
					in_t = false
					cur_valid = false
					clear(&txt_buf)
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						if c, r, rok := parse_cell_ref(rv); rok && r <= u64(MAX_SHEET_ROWS) {
							cur_col = c
							cur_row = u32(r)
							cur_valid = true
						}
					}
				}
			} else if !in_text {
				if loc == "text" && !tok.self_closing && xr.depth == comment_depth + 1 {
					in_text = true
					text_depth = xr.depth
				}
			} else if !in_t {
				if loc == "t" && !tok.self_closing {
					in_t = true
					t_depth = xr.depth
				}
			}
		case .End_Elem:
			if in_comment {
				if in_t && xr.depth < t_depth {
					in_t = false
				}
				if in_text && xr.depth < text_depth {
					in_text = false
				}
				if xr.depth < comment_depth {
					in_comment = false
					if cur_valid && len(txt_buf) > 0 {
						cp := strings.clone(string(txt_buf[:]), allocator) or_return
						if _, aerr := append(out, Xlsx_Comment_Item{col = cur_col, row = cur_row, text = cp}); aerr != nil {
							delete(cp, allocator)
							return false, aerr
						}
					}
				}
			}
		case .Text:
			if in_comment && in_text && in_t && cur_valid {
				if u64(len(txt_buf)) + u64(len(tok.text)) > mem_limit {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&txt_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}

// Parses modern Excel threaded comments (`xl/threadedComments/threadedComment*.xml`) into `out`.
@(private, require_results)
xlsx_parse_threaded_comments_xml :: proc(
	xml_bytes: []u8,
	out: ^[dynamic]Xlsx_Comment_Item,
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
	txt_buf := make([dynamic]u8, allocator)
	defer delete(txt_buf)

	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	in_tc := false
	tc_depth := 0
	in_text := false
	text_depth := 0
	cur_col := 0
	cur_row := u32(0)
	cur_valid := false

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !in_tc {
				if loc == "threadedComment" && !tok.self_closing {
					in_tc = true
					tc_depth = xr.depth
					in_text = false
					cur_valid = false
					clear(&txt_buf)
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						if c, r, rok := parse_cell_ref(rv); rok && r <= u64(MAX_SHEET_ROWS) {
							cur_col = c
							cur_row = u32(r)
							cur_valid = true
						}
					}
				}
			} else if !in_text {
				if loc == "text" && !tok.self_closing && xr.depth == tc_depth + 1 {
					in_text = true
					text_depth = xr.depth
				}
			}
		case .End_Elem:
			if in_tc {
				if in_text && xr.depth < text_depth {
					in_text = false
				}
				if xr.depth < tc_depth {
					in_tc = false
					if cur_valid && len(txt_buf) > 0 {
						cp := strings.clone(string(txt_buf[:]), allocator) or_return
						if _, aerr := append(out, Xlsx_Comment_Item{col = cur_col, row = cur_row, text = cp}); aerr != nil {
							delete(cp, allocator)
							return false, aerr
						}
					}
				}
			}
		case .Text:
			if in_tc && in_text && cur_valid {
				if u64(len(txt_buf)) + u64(len(tok.text)) > mem_limit {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&txt_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
			}
		}
	}
}
