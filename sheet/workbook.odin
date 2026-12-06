package sheet

import "base:runtime"
import "core:math"
import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"

// Shared parsed workbook intermediate representation, compact 16-byte `Cell`,
// numeric/column-reference parsers, sheet selection, and row-expansion helpers.

@(private)
Cell_Kind :: enum u8 {
	Empty,
	Bool,
	Int,
	Float,
	String,
}

@(private)
Cell_Span :: struct {
	lo: u32,
	n:  u32,
}

// Active field is selected exclusively by `Cell.kind`.
@(private)
Cell_Payload :: struct #raw_union {
	b:   bool,
	i:   i64,
	f:   f64,
	str: Cell_Span,
}

@(private)
Cell :: struct {
	val:  Cell_Payload,
	kind: Cell_Kind,
}
#assert(size_of(Cell) == 16)

@(private)
cell_bool :: #force_inline proc "contextless" (v: bool) -> Cell {
	return {val = {b = v}, kind = .Bool}
}

@(private)
cell_int :: #force_inline proc "contextless" (v: i64) -> Cell {
	return {val = {i = v}, kind = .Int}
}

@(private)
cell_float :: #force_inline proc "contextless" (v: f64) -> Cell {
	return {val = {f = v}, kind = .Float}
}

@(private)
cell_str :: #force_inline proc "contextless" (lo, n: u32) -> Cell {
	return {val = {str = {lo = lo, n = n}}, kind = .String}
}

@(private)
Parsed_Row :: struct {
	cell_lo: u32,
	cell_n:  u32,
}

@(private)
Parsed_Sheet :: struct {
	name_lo:  u32,
	name_n:   u32,
	rows:     [dynamic]Parsed_Row,
	cells:    [dynamic]Cell,
	max_cols: int,
}

@(private)
Parsed_Workbook :: struct {
	sheets:    [dynamic]Parsed_Sheet,
	strings:   [dynamic]u8,
	tolerated: bool,
	allocator: runtime.Allocator,
}

@(private)
workbook_init :: proc(wb: ^Parsed_Workbook, allocator: runtime.Allocator) {
	wb^ = {
		sheets    = make([dynamic]Parsed_Sheet, allocator),
		strings   = make([dynamic]u8, allocator),
		allocator = allocator,
	}
}

@(private)
workbook_destroy :: proc(wb: ^Parsed_Workbook) {
	if wb == nil {
		return
	}
	for &s in wb.sheets {
		delete(s.rows)
		delete(s.cells)
	}
	delete(wb.sheets)
	delete(wb.strings)
	wb^ = {}
}

@(private, require_results)
wb_intern :: proc(wb: ^Parsed_Workbook, text: string, budget: tape.Budget) -> (lo, n: u32, err: tape.Error) {
	limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if u64(len(text)) > u64(max(u32)) || u64(len(wb.strings)) + u64(len(text)) > u64(max(u32)) {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	if u64(len(wb.strings)) + u64(len(text)) > limit {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	lo = u32(len(wb.strings))
	n = u32(len(text))
	if len(text) > 0 {
		if _, aerr := append(&wb.strings, ..transmute([]u8)text); aerr != nil {
			return 0, 0, aerr
		}
	}
	return lo, n, nil
}

@(private)
wb_str :: #force_inline proc "contextless" (wb: ^Parsed_Workbook, lo, n: u32) -> string #no_bounds_check {
	if n == 0 {
		return ""
	}
	return string(wb.strings[lo:][:n])
}

// Encodes 0-based column index to Excel column letters (0 -> "A", 25 -> "Z", 26 -> "AA").
@(private)
col_index_to_letters :: proc "contextless" (col: int, buf: []u8) -> string {
	tmp: [8]u8
	k := 0
	v := col + 1
	for v > 0 && k < len(tmp) {
		rem := (v - 1) % 26
		tmp[k] = u8('A' + rem)
		k += 1
		v = (v - 1) / 26
	}
	if k > len(buf) {
		return ""
	}
	for i in 0 ..< k {
		buf[i] = tmp[k - 1 - i]
	}
	return string(buf[:k])
}

// Decodes an Excel cell reference like "C2" or "AA15" into 0-based column index.
@(private)
parse_col_ref :: proc "contextless" (ref: string) -> (col: int, ok: bool) #no_bounds_check {
	n := len(ref)
	if n < 2 {
		return 0, false
	}
	i := 0
	acc := 0
	for i < n {
		c := ref[i]
		if c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		if c < 'A' || c > 'Z' {
			break
		}
		if i >= 3 {
			return 0, false
		}
		acc = acc * 26 + int(c - 'A' + 1)
		i += 1
	}
	if i == 0 || i >= n {
		return 0, false
	}
	row_nz := false
	for j in i ..< n {
		c := ref[j]
		if c < '0' || c > '9' {
			return 0, false
		}
		if c != '0' {
			row_nz = true
		}
	}
	if !row_nz {
		return 0, false
	}
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS {
		return 0, false
	}
	return col, true
}

// Parses a base-10 unsigned integer in `[min_val, max_val]`.
@(private)
parse_uint_range :: proc "contextless" (s: string, min_val: u64, max_val: u64) -> (val: u64, ok: bool) #no_bounds_check {
	if len(s) == 0 {
		return 0, false
	}
	acc := u64(0)
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if d > max_val || acc > (max_val - d) / 10 {
			return 0, false
		}
		acc = acc * 10 + d
	}
	if acc < min_val {
		return 0, false
	}
	return acc, true
}

// Parses a decimal string as exact `i64` (when integral) or finite `f64`.
@(private)
parse_sheet_number :: proc(raw: string) -> (cell: Cell, ok: bool) #no_bounds_check {
	s := raw
	slen := len(s)
	if slen == 0 {
		return {}, false
	}
	if s[0] <= ' ' || s[slen - 1] <= ' ' {
		lo := 0
		hi := slen
		for lo < hi && (s[lo] == ' ' || s[lo] == '\t' || s[lo] == '\r' || s[lo] == '\n') {
			lo += 1
		}
		for hi > lo && (s[hi - 1] == ' ' || s[hi - 1] == '\t' || s[hi - 1] == '\r' || s[hi - 1] == '\n') {
			hi -= 1
		}
		s = s[lo:hi]
		slen = len(s)
		if slen == 0 {
			return {}, false
		}
	}

	idx := 0
	neg := false
	if s[0] == '-' {
		neg = true
		idx = 1
	} else if s[0] == '+' {
		idx = 1
		// Reject double signs like `+-5` or `++5`.
		if idx >= slen || s[idx] == '-' || s[idx] == '+' {
			return {}, false
		}
	}
	if idx >= slen {
		return {}, false
	}

	// Single-pass exact signed 64-bit integer fast path; falls back to float on `.`, `e`/`E`, or i64 overflow.
	limit := u64(1) << 63 if neg else u64(max(i64))
	acc := u64(0)
	is_int := true
	overflow := false
	for j in idx ..< slen {
		c := s[j]
		if c < '0' || c > '9' {
			is_int = false
			break
		}
		if !overflow {
			d := u64(c - '0')
			if acc > (limit - d) / 10 {
				overflow = true
			} else {
				acc = acc * 10 + d
			}
		}
	}
	if is_int && !overflow {
		val := min(i64) if (neg && acc == (u64(1) << 63)) else (-i64(acc) if neg else i64(acc))
		return cell_int(val), true
	}

	norm := s[1:] if s[0] == '+' else s
	num, num_ok := parse_float_text(norm)
	if !num_ok {
		return {}, false
	}
	return cell_float(num), true
}

@(private = "file")
decode_strict_float :: proc(b: []u8) -> (val: f64, ok: bool) {
	num, valid := spell.number_strict(b, 0, u64(len(b)))
	if !valid {
		return 0, false
	}
	switch num.kind {
	case .Int:   return f64(i64(num.bits)), true
	case .Uint:  return f64(num.bits), true
	case .Float:
		fv := transmute(f64)num.bits
		if math.is_nan(fv) || math.is_inf(fv, 0) {
			return 0, false
		}
		return fv, true
	case .Wide:
		fv, fok := strconv.parse_f64(string(b))
		if !fok || math.is_nan(fv) || math.is_inf(fv, 0) {
			return 0, false
		}
		return fv, true
	}
	return 0, false
}

@(private = "file")
parse_float_text :: proc(s: string) -> (val: f64, ok: bool) {
	b := transmute([]u8)s
	if fv, fok := decode_strict_float(b); fok {
		return fv, true
	}
	// Normalize non-JSON spreadsheet forms like `.5`, `-.5`, `5.`, or `01.5`.
	buf: [128]u8
	if len(s) == 0 || len(s) > len(buf) - 4 {
		return 0, false
	}
	dots := 0
	for c in b {
		if c == '.' {
			dots += 1
			if dots > 1 {
				return 0, false
			}
		}
	}
	w := 0
	i := 0
	if s[0] == '-' {
		buf[0] = '-'
		w = 1
		i = 1
	}
	for i + 1 < len(s) && s[i] == '0' && s[i + 1] >= '0' && s[i + 1] <= '9' {
		i += 1
	}
	if i < len(s) && s[i] == '.' {
		buf[w] = '0'
		w += 1
	}
	for i < len(s) {
		if w + 2 > len(buf) { return 0, false }
		c := s[i]
		buf[w] = c
		w += 1
		i += 1
		if c == '.' && (i >= len(s) || s[i] < '0' || s[i] > '9') {
			buf[w] = '0'
			w += 1
		}
	}
	return decode_strict_float(buf[:w])
}

// Step budget helper.
@(private, require_results)
bump_steps :: #force_inline proc "contextless" (steps: ^u64, limit: u64, delta: u64 = 1) -> tape.Error {
	if limit == 0 {
		return nil
	}
	if delta > limit || steps^ > limit - delta {
		return tape.Exceeded{at = 0, kind = .Steps}
	}
	steps^ += delta
	return nil
}

// Materializes deferred non-trailing empty rows into `ps` with full node/memory/step guards.
// Shared by XLSX and ODS worksheet parsers so trailing blank rows cost O(1) while interior blanks preserve row order.
@(private, require_results)
flush_pending_empty_rows :: proc(
	ps: ^Parsed_Sheet,
	pending_empty_rows: ^u64,
	trim_n: int,
	no_header: bool,
	node_cell_cap: u64,
	total_cells: ^u64,
	budget: tape.Budget,
	steps: ^u64,
	step_limit: u64,
) -> tape.Error {
	pend := pending_empty_rows^
	if pend == 0 {
		return nil
	}
	if pend > u64(MAX_SHEET_ROWS) || u64(len(ps.rows)) + pend >= u64(MAX_SHEET_ROWS) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	eff_cols := u64(1) if no_header else max(u64(ps.max_cols), u64(trim_n), u64(1))
	if total_cells^ > node_cell_cap || pend > (node_cell_cap - total_cells^) / eff_cols {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if budget.nodes > 0 && (pend > u64(budget.nodes) + 1 || u64(len(ps.rows)) + pend > u64(budget.nodes) + 1) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if (u64(len(ps.rows)) + pend) * size_of(Parsed_Row) > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	if step_limit > 0 {
		bump_steps(steps, step_limit, pend) or_return
	}
	old_n := len(ps.rows)
	new_n := old_n + int(pend)
	non_zero_resize(&ps.rows, new_n) or_return
	empty_row := Parsed_Row{cell_lo = u32(len(ps.cells)), cell_n = 0}
	for k in old_n ..< new_n {
		ps.rows[k] = empty_row
	}
	total_cells^ += pend * eff_cols
	pending_empty_rows^ = 0
	return nil
}

// Formats a cell value to a string (for header row cells that are numbers or booleans).
// Invariant: `len(scratch) >= 40`.
@(private)
cell_header_text :: proc "contextless" (wb: ^Parsed_Workbook, cell: Cell, col: int, scratch: []u8) -> string {
	switch cell.kind {
	case .String:
		return wb_str(wb, cell.val.str.lo, cell.val.str.n)
	case .Int:
		k := spell.put_i64(raw_data(scratch), cell.val.i)
		return string(scratch[:k])
	case .Float:
		s, ok := spell.float64_text(cell.val.f, scratch)
		return s if ok else col_index_to_letters(col, scratch)
	case .Bool:
		return "true" if cell.val.b else "false"
	case .Empty:
		return col_index_to_letters(col, scratch)
	}
	return col_index_to_letters(col, scratch)
}

// Selects a single sheet index by exact name first, then 0-based non-negative integer index.
@(private)
select_sheet_index :: proc "contextless" (names: []string, selector: string) -> (idx: int, ok: bool) {
	if len(names) == 0 {
		return -1, false
	}
	if selector == "" {
		return 0, true
	}
	for nm, i in names {
		if nm == selector {
			return i, true
		}
	}
	parsed, pok := parse_uint_range(selector, 0, u64(len(names) - 1))
	if !pok {
		return -1, false
	}
	return int(parsed), true
}
