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

@(private = "file")
parse_a1_col_letters :: #force_inline proc "contextless" (s: string, start: int) -> (col: int, end: int, ok: bool) #no_bounds_check {
	i := start
	acc := 0
	for i < len(s) {
		c := s[i]
		if c >= 'a' && c <= 'z' { c -= 'a' - 'A' }
		if c < 'A' || c > 'Z' { break }
		if i - start >= 3 { return 0, 0, false }
		acc = acc * 26 + int(c - 'A' + 1)
		i += 1
	}
	if i == start { return 0, 0, false }
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS { return 0, 0, false }
	return col, i, true
}

@(private = "file")
parse_a1_row_digits :: #force_inline proc "contextless" (s: string, start: int) -> (row: u32, ok: bool) #no_bounds_check {
	if start >= len(s) { return 0, false }
	racc := u64(0)
	for j in start ..< len(s) {
		c := s[j]
		if c < '0' || c > '9' || racc > u64(MAX_SHEET_ROWS) { return 0, false }
		racc = racc * 10 + u64(c - '0')
	}
	if racc < 1 || racc > u64(MAX_SHEET_ROWS) { return 0, false }
	return u32(racc), true
}

// Parses an A1 cell reference with optional `$` absolute anchors (`A1`, `$A1`, `A$1`, `$AA$123`).
@(private)
parse_a1_ref_abs :: #force_inline proc "contextless" (s: string) -> (col: int, row: u32, col_abs, row_abs, ok: bool) #no_bounds_check {
	n := len(s)
	if n < 2 { return 0, 0, false, false, false }
	i := 0
	if s[i] == '$' { col_abs = true; i += 1 }
	c_idx, next, cok := parse_a1_col_letters(s, i)
	if !cok || next >= n { return 0, 0, false, false, false }
	i = next
	if s[i] == '$' { row_abs = true; i += 1 }
	r_num, rok := parse_a1_row_digits(s, i)
	if !rok { return 0, 0, false, false, false }
	return c_idx, r_num, col_abs, row_abs, true
}

@(private = "file")
parse_a1_col_only :: proc "contextless" (s: string) -> (col: int, ok: bool) {
	if len(s) == 0 { return 0, false }
	i := 1 if s[0] == '$' else 0
	c_idx, end, cok := parse_a1_col_letters(s, i)
	return c_idx, cok && end == len(s)
}

@(private = "file")
parse_a1_row_only :: proc "contextless" (s: string) -> (row: u32, ok: bool) {
	if len(s) == 0 { return 0, false }
	i := 1 if s[0] == '$' else 0
	return parse_a1_row_digits(s, i)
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
// Parses a single-quoted sheet name prefix ending in `sep` (`!` for A1, `.` for ODF), unescaping `''`.
@(private)
parse_quoted_sheet_prefix :: proc(s: string, sep: u8, sheet_buf: ^[dynamic]u8) -> (name, rest: string, ok: bool) {
	if len(s) < 3 || s[0] != '\'' { return "", "", false }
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
	if !found_end || i + 1 >= len(s) || s[i + 1] != sep {
		return "", "", false
	}
	inner := s[1:i]
	if has_escaped && sheet_buf != nil {
		clear(sheet_buf)
		k := 0
		for k < len(inner) {
			if inner[k] == '\'' && k + 1 < len(inner) && inner[k + 1] == '\'' {
				if _, aerr := append(sheet_buf, '\''); aerr != nil { return "", "", false }
				k += 2
			} else {
				if _, aerr := append(sheet_buf, inner[k]); aerr != nil { return "", "", false }
				k += 1
			}
		}
		name = string(sheet_buf[:])
	} else {
		name = inner
	}
	return name, s[i + 2:], true
}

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
		sn, r, qok := parse_quoted_sheet_prefix(s, '!', sheet_buf)
		if !qok { return "", false, 0, 0, 0, 0, false }
		sheet_name, has_sheet, rest = sn, true, r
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

@(private)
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
		// Double-quoted string literal (`"..."` with `""` escape) or single-quoted sheet name.
		if c == '"' || c == '\'' {
			end := skip_quoted_bytes(b, i, c)
			append(dst, ..b[i:end]) or_return
			i = end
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
			if p, rok := scan_a1_ref_at(b, i); rok {
				if col, row, col_abs, row_abs, pok := parse_a1_ref_abs(string(b[i:p])); pok {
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
					i = p
					continue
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

@(private)
skip_quoted_bytes :: #force_inline proc "contextless" (b: []u8, start: int, q: u8) -> int #no_bounds_check {
	i := start + 1
	n := len(b)
	for i < n {
		if b[i] == q {
			i += 1
			if i < n && b[i] == q { i += 1; continue }
			break
		}
		i += 1
	}
	return i
}

@(private = "file")
needs_sheet_name_quoting :: proc "contextless" (name: string) -> bool #no_bounds_check {
	if len(name) == 0 { return true }
	for i in 0 ..< len(name) {
		c := name[i]
		if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {
			return true
		}
	}
	return name[0] >= '0' && name[0] <= '9'
}

@(private, require_results)
append_quoted_sheet_name :: proc(dst: ^[dynamic]u8, name: string) -> runtime.Allocator_Error {
	if !needs_sheet_name_quoting(name) {
		return append_str(dst, name)
	}
	append(dst, '\'') or_return
	for i in 0 ..< len(name) {
		if name[i] == '\'' { append(dst, '\'') or_return }
		append(dst, name[i]) or_return
	}
	_, err := append(dst, '\'')
	return err
}

@(private = "file")
is_a1_ref_token :: proc "contextless" (s: string) -> bool #no_bounds_check {
	if _, _, _, _, ok := parse_a1_ref_abs(s); ok { return true }
	// Accept whole-column (`$A` / `A`) or whole-row (`$1` / `1`) endpoints for ranges/links.
	p := 1 if (len(s) > 0 && s[0] == '$') else 0
	if p >= len(s) { return false }
	rem := s[p:]
	if len(rem) <= 3 && ((rem[0] >= 'A' && rem[0] <= 'Z') || (rem[0] >= 'a' && rem[0] <= 'z')) {
		for i in 1 ..< len(rem) {
			c := rem[i]
			if !((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) { return false }
		}
		return true
	}
	if len(rem) <= 7 && rem[0] >= '0' && rem[0] <= '9' {
		for i in 1 ..< len(rem) {
			if rem[i] < '0' || rem[i] > '9' { return false }
		}
		return true
	}
	return false
}

// Parses one ODF bracket endpoint `[ [$] ( 'Sheet ''Name''' | Sheet ) ] . <ref>`.
@(private = "file")
split_odf_endpoint :: proc(ep: string, sheet_buf: ^[dynamic]u8) -> (sh: string, has_sh: bool, ref: string, ok: bool) {
	if len(ep) < 2 { return "", false, "", false }
	if ep[0] == '.' {
		r := ep[1:]
		return "", false, r, is_a1_ref_token(r)
	}
	start := 1 if ep[0] == '$' else 0
	if start >= len(ep) { return "", false, "", false }
	if ep[start] == '\'' {
		sn, r, qok := parse_quoted_sheet_prefix(ep[start:], '.', sheet_buf)
		if !qok || !is_a1_ref_token(r) { return "", false, "", false }
		return sn, len(sn) > 0, r, true
	}
	dot := strings.index_byte(ep[start:], '.')
	if dot <= 0 { return "", false, "", false }
	sn := ep[start:start + dot]
	r := ep[start + dot + 1:]
	if !is_a1_ref_token(r) { return "", false, "", false }
	return sn, true, r, true
}

@(private = "file")
split_colon_outside_quotes :: proc "contextless" (b: []u8) -> int #no_bounds_check {
	i := 0
	for i < len(b) {
		if b[i] == '\'' {
			i = skip_quoted_bytes(b, i, '\'')
			continue
		}
		if b[i] == ':' { return i }
		i += 1
	}
	return -1
}

@(private = "file", require_results)
try_emit_odf_ref_as_xlsx :: proc(inner: string, dst: ^[dynamic]u8, sheet_buf: ^[dynamic]u8) -> (ok: bool, err: runtime.Allocator_Error) {
	colon := split_colon_outside_quotes(transmute([]u8)inner)
	ep1 := inner if colon < 0 else inner[:colon]
	sh1, has_sh1, r1, ok1 := split_odf_endpoint(ep1, sheet_buf)
	if !ok1 { return false, nil }
	sh1_owned := ""
	if has_sh1 && len(sheet_buf^) > 0 && raw_data(sh1) == raw_data(sheet_buf^) {
		// Copy unescaped sheet1 before ep2 can reuse sheet_buf.
		sh1_owned = strings.clone(sh1, sheet_buf.allocator) or_return
		sh1 = sh1_owned
	}
	defer if len(sh1_owned) > 0 { delete(sh1_owned, sheet_buf.allocator) }

	sh2, r2 := "", ""
	has_sh2 := false
	if colon >= 0 {
		ep2 := inner[colon + 1:]
		ok2: bool
		sh2, has_sh2, r2, ok2 = split_odf_endpoint(ep2, sheet_buf)
		if !ok2 { return false, nil }
	}
	if has_sh1 {
		append_quoted_sheet_name(dst, sh1) or_return
		append(dst, '!') or_return
	}
	append_str(dst, r1) or_return
	if colon >= 0 {
		append(dst, ':') or_return
		if has_sh2 && (!has_sh1 || sh2 != sh1) {
			append_quoted_sheet_name(dst, sh2) or_return
			append(dst, '!') or_return
		}
		append_str(dst, r2) or_return
	}
	return true, nil
}

// Translates ODF bracketed references (`[.A1]`, `[.A1:.B2]`, `[Sheet2.A1]`) to Excel A1 syntax.
// Returns `changed = false` with untouched `dst` when `formula` has no ODF bracketed refs.
@(private, require_results)
formula_odf_to_xlsx :: proc(formula: string, dst: ^[dynamic]u8) -> (out: string, changed: bool, err: runtime.Allocator_Error) {
	if strings.index_byte(formula, '[') < 0 {
		return formula, false, nil
	}
	clear(dst)
	sheet_buf: [dynamic]u8
	sheet_buf.allocator = dst.allocator
	defer delete(sheet_buf)
	b := transmute([]u8)formula
	n := len(b)
	i := 0
	for i < n {
		c := b[i]
		if c == '"' {
			end := skip_quoted_bytes(b, i, '"')
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		if c == '[' {
			end := i + 1
			for end < n && b[end] != ']' {
				if b[end] == '\'' {
					end = skip_quoted_bytes(b, end, '\'')
					continue
				}
				end += 1
			}
			if end < n && b[end] == ']' {
				before := len(dst)
				ok, eerr := try_emit_odf_ref_as_xlsx(string(b[i + 1:end]), dst, &sheet_buf)
				if eerr != nil { return "", false, eerr }
				if ok {
					changed = true
					i = end + 1
					continue
				}
				resize(dst, before) or_return
				append(dst, ..b[i:end + 1]) or_return
				i = end + 1
				continue
			}
		}
		append(dst, c) or_return
		i += 1
	}
	if !changed { return formula, false, nil }
	return string(dst[:]), true, nil
}

@(private = "file")
scan_a1_ref_at :: proc "contextless" (b: []u8, start: int) -> (end: int, ok: bool) #no_bounds_check {
	n := len(b)
	p := start
	if p < n && b[p] == '$' { p += 1 }
	col_s := p
	for p < n && ((b[p] >= 'A' && b[p] <= 'Z') || (b[p] >= 'a' && b[p] <= 'z')) && p - col_s < 4 {
		p += 1
	}
	col_len := p - col_s
	if col_len < 1 || col_len > 3 { return start, false }
	if p < n && b[p] == '$' { p += 1 }
	row_s := p
	for p < n && b[p] >= '0' && b[p] <= '9' && p - row_s < 8 {
		p += 1
	}
	row_len := p - row_s
	if row_len < 1 || row_len > 7 { return start, false }
	if p < n && (is_formula_ident_byte(b[p]) || b[p] == '(' || b[p] == '!') {
		return start, false
	}
	if _, _, _, _, rok := parse_a1_ref_abs(string(b[start:p])); !rok {
		return start, false
	}
	return p, true
}

@(private = "file", require_results)
append_odf_ref_at :: proc(dst: ^[dynamic]u8, b: []u8, sheet_bytes: []u8, ref_start: int, r1_end: int) -> (next: int, err: runtime.Allocator_Error) {
	append(dst, '[') or_return
	if len(sheet_bytes) > 0 { append(dst, ..sheet_bytes) or_return }
	append(dst, '.') or_return
	append(dst, ..b[ref_start:r1_end]) or_return
	next = r1_end
	if next < len(b) && b[next] == ':' {
		if r2_end, ok2 := scan_a1_ref_at(b, next + 1); ok2 {
			append(dst, ':') or_return
			append(dst, '.') or_return
			append(dst, ..b[next + 1:r2_end]) or_return
			next = r2_end
		}
	}
	append(dst, ']') or_return
	return next, nil
}

// Translates Excel A1 references (`A2`, `$A$2`, `A2:B2`, `Sheet2!A2`, `'My Sheet'!A2:B5`)
// to OpenFormula bracketed syntax (`[.A2]`, `[.$A$2]`, `[.A2:.B2]`, `[Sheet2.A2]`, `['My Sheet'.A2:.B5]`).
@(private, require_results)
formula_xlsx_to_odf :: proc(formula: string, dst: ^[dynamic]u8) -> (out: string, changed: bool, err: runtime.Allocator_Error) {
	clear(dst)
	b := transmute([]u8)formula
	n := len(b)
	i := 0
	for i < n {
		c := b[i]
		if c == '"' {
			end := skip_quoted_bytes(b, i, '"')
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		if c == '[' {
			end := i + 1
			depth := 1
			for end < n && depth > 0 {
				if b[end] == '\'' { end = skip_quoted_bytes(b, end, '\''); continue }
				if b[end] == '[' { depth += 1 } else if b[end] == ']' { depth -= 1 }
				end += 1
			}
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		if c == '\'' {
			end := skip_quoted_bytes(b, i, '\'')
			if end < n && b[end] == '!' {
				if r1_end, ok1 := scan_a1_ref_at(b, end + 1); ok1 {
					i = append_odf_ref_at(dst, b, b[i:end], end + 1, r1_end) or_return
					changed = true
					continue
				}
			}
			append(dst, ..b[i:end]) or_return
			i = end
			continue
		}
		if (c == '$' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') &&
		   (i == 0 || !is_formula_ident_byte(b[i - 1])) {
			if c != '$' {
				p := i
				for p < n && is_formula_ident_byte(b[p]) && b[p] != '.' { p += 1 }
				if p > i && p < n && b[p] == '!' {
					if r1_end, ok1 := scan_a1_ref_at(b, p + 1); ok1 {
						i = append_odf_ref_at(dst, b, b[i:p], p + 1, r1_end) or_return
						changed = true
						continue
					}
				}
			}
			if c != '_' && !(c >= '0' && c <= '9') {
				if r1_end, ok1 := scan_a1_ref_at(b, i); ok1 {
					i = append_odf_ref_at(dst, b, nil, i, r1_end) or_return
					changed = true
					continue
				}
			}
		}
		append(dst, c) or_return
		i += 1
	}
	if !changed { return formula, false, nil }
	return string(dst[:]), true, nil
}

// Translates an internal hyperlink target between ODF (`#Sheet.A1`) and Excel (`Sheet!A1`).
@(private, require_results)
translate_internal_link :: proc(link: string, to_ods: bool, dst: ^[dynamic]u8) -> (out: string, translated: bool, err: runtime.Allocator_Error) {
	if len(link) == 0 || link[0] != '#' {
		return link, false, nil
	}
	body := link[1:]
	if len(body) == 0 {
		return "" if !to_ods else link, false, nil
	}
	clear(dst)
	sheet_buf: [dynamic]u8
	sheet_buf.allocator = dst.allocator
	defer delete(sheet_buf)
	if !to_ods {
		if strings.index_byte(body, '!') >= 0 || strings.index_byte(body, '.') < 0 {
			return body, false, nil
		}
		ok := try_emit_odf_ref_as_xlsx(body, dst, &sheet_buf) or_return
		if !ok { return body, false, nil }
		return string(dst[:]), true, nil
	}
	// to_ods == true: convert `#Sheet!A1[:B2]` -> `#Sheet.A1[:B2]`
	if strings.index_byte(body, '!') < 0 {
		return link, false, nil
	}
	sn, has_sh, rest := "", false, body
	if body[0] == '\'' {
		s, r, qok := parse_quoted_sheet_prefix(body, '!', &sheet_buf)
		if !qok { return link, false, nil }
		sn, has_sh, rest = s, true, r
	} else {
		bang := strings.index_byte(body, '!')
		if bang <= 0 { return link, false, nil }
		sn, has_sh, rest = body[:bang], true, body[bang + 1:]
	}
	colon := strings.index_byte(rest, ':')
	r1 := rest if colon < 0 else rest[:colon]
	r2 := "" if colon < 0 else rest[colon + 1:]
	if !is_a1_ref_token(r1) || (colon >= 0 && !is_a1_ref_token(r2)) {
		return link, false, nil
	}
	append(dst, '#') or_return
	if has_sh {
		append_quoted_sheet_name(dst, sn) or_return
	}
	append(dst, '.') or_return
	append_str(dst, r1) or_return
	if colon >= 0 {
		append(dst, ':') or_return
		append(dst, '.') or_return
		append_str(dst, r2) or_return
	}
	return string(dst[:]), true, nil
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

// Shared OPC `_rels/*.rels` XML walker invoking `on_rel` for each `<Relationship>` with `Id` and `Target`.
@(private, require_results)
xlsx_walk_rels_xml :: proc(
	xml_bytes: []u8,
	max_depth: u64,
	lax_utf8: bool,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
	user: rawptr,
	on_rel: proc(user: rawptr, attrs: []Xml_Attr, id_s, tgt_s, type_s, target_mode: string, allocator: runtime.Allocator) -> tape.Error,
) -> (tolerated: bool, err: tape.Error) {
	xr: Xml_Reader
	xml_reader_init(&xr, xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator) or_return
	defer xml_reader_destroy(&xr)

	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	id_buf := make([dynamic]u8, allocator)
	defer delete(id_buf)
	tgt_buf := make([dynamic]u8, allocator)
	defer delete(tgt_buf)
	type_buf := make([dynamic]u8, allocator)
	defer delete(type_buf)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		if tok.kind != .Start_Elem || xml_tok_local(tok) != "Relationship" {
			continue
		}
		attrs := xml_attrs(&xr)
		id_attr, has_id := xml_find_attr(attrs, "Id")
		tgt_attr, has_tgt := xml_find_attr(attrs, "Target")
		if !has_id || !has_tgt { continue }
		type_s := ""
		if type_attr, has_type := xml_find_attr(attrs, "Type"); has_type {
			type_s = xml_attr_value(type_attr, &type_buf) or_return
		}
		tm_s := ""
		if tm_attr, has_tm := xml_find_attr(attrs, "TargetMode"); has_tm {
			tm_s = xml_attr_value(tm_attr, &scratch) or_return
		}
		id_s := xml_attr_value(id_attr, &id_buf) or_return
		tgt_s := xml_attr_value(tgt_attr, &tgt_buf) or_return
		on_rel(user, attrs, id_s, tgt_s, type_s, tm_s, allocator) or_return
	}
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
	Ctx :: struct {
		base_dir: string,
		rels:     ^[dynamic]Xlsx_Sheet_Rel,
	}
	c := Ctx{base_dir = base_dir, rels = rels}
	on_rel :: proc(user: rawptr, attrs: []Xml_Attr, id_s, tgt_s, ts, tm: string, allocator: runtime.Allocator) -> tape.Error {
		_ = attrs
		c := (^Ctx)(user)
		is_external := len(tm) > 0 && spell.ascii_eq_fold(tm, "External")
		kind := Xlsx_Sheet_Rel_Kind.Other
		switch {
		case strings.has_suffix(ts, "/table"):           kind = .Table
		case strings.has_suffix(ts, "/comments"):        kind = .Comments
		case strings.has_suffix(ts, "/threadedComment"): kind = .Threaded_Comments
		case strings.has_suffix(ts, "/drawing"):         kind = .Drawing
		case strings.has_suffix(ts, "/vmlDrawing"):      kind = .Vml_Drawing
		case strings.has_suffix(ts, "/pivotTable"):      kind = .Pivot_Table
		case strings.has_suffix(ts, "/hyperlink"):       kind = .Hyperlink
		}
		if kind == .Other || (is_external && kind != .Hyperlink) {
			return nil
		}
		id_copy := strings.clone(id_s, allocator) or_return
		resolved: string
		if kind == .Hyperlink {
			rcopy, cerr := strings.clone(tgt_s, allocator)
			if cerr != nil { delete(id_copy, allocator); return cerr }
			resolved = rcopy
		} else {
			rres, rerr := xlsx_resolve_rel_target(c.base_dir, tgt_s, allocator)
			if rerr != nil {
				delete(id_copy, allocator)
				if ae, is_ae := rerr.(runtime.Allocator_Error); is_ae { return ae }
				return nil
			}
			resolved = rres
		}
		if _, aerr := append(c.rels, Xlsx_Sheet_Rel{id = id_copy, target = resolved, kind = kind}); aerr != nil {
			delete(id_copy, allocator)
			delete(resolved, allocator)
			return aerr
		}
		return nil
	}
	return xlsx_walk_rels_xml(xml_bytes, max_depth, lax_utf8, steps, step_limit, allocator, &c, on_rel)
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

// Shared parser for legacy comments (`xl/comments*.xml`) and threaded comments (`threadedComment*.xml`).
@(private = "file", require_results)
xlsx_parse_comments_common :: proc(
	xml_bytes: []u8,
	out: ^[dynamic]Xlsx_Comment_Item,
	item_tag: string,
	need_t: bool,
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
	in_item, in_text, in_t, cur_valid := false, false, false, false
	item_depth, text_depth, t_depth := 0, 0, 0
	cur_col := 0
	cur_row := u32(0)

	for {
		tok := xml_next(&xr) or_return
		if tok.kind == .Eof {
			return xr.tolerated, nil
		}
		#partial switch tok.kind {
		case .Start_Elem:
			loc := xml_tok_local(tok)
			if !in_item {
				if loc == item_tag && !tok.self_closing {
					in_item, item_depth = true, xr.depth
					in_text, in_t, cur_valid = false, false, false
					clear(&txt_buf)
					if ref_a, has_ref := xml_find_attr(xml_attrs(&xr), "ref"); has_ref {
						rv := xml_attr_value(ref_a, &scratch) or_return
						if c, r, rok := parse_cell_ref(rv); rok && r <= u64(MAX_SHEET_ROWS) {
							cur_col, cur_row, cur_valid = c, u32(r), true
						}
					}
				}
			} else if !in_text {
				if loc == "text" && !tok.self_closing && xr.depth == item_depth + 1 {
					in_text, text_depth = true, xr.depth
				}
			} else if need_t && !in_t {
				if loc == "t" && !tok.self_closing {
					in_t, t_depth = true, xr.depth
				}
			}
		case .End_Elem:
			if in_item {
				if in_t && xr.depth < t_depth { in_t = false }
				if in_text && xr.depth < text_depth { in_text = false }
				if xr.depth < item_depth {
					in_item = false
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
			if in_item && in_text && (!need_t || in_t) && cur_valid {
				if u64(len(txt_buf)) + u64(len(tok.text)) > mem_limit {
					return false, tape.Exceeded{at = 0, kind = .Memory}
				}
				xml_unescape_append(&txt_buf, tok.text, tok.is_cdata, tok.has_amp) or_return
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
	return xlsx_parse_comments_common(xml_bytes, out, "comment", true, budget, max_depth, lax_utf8, steps, step_limit, allocator)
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
	return xlsx_parse_comments_common(xml_bytes, out, "threadedComment", false, budget, max_depth, lax_utf8, steps, step_limit, allocator)
}
