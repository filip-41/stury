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
	val:       Cell_Payload,
	kind:      Cell_Kind,
	date_kind: tape.Date_Kind, // `.None` unless `kind == .String` and the text is a native date/time
}
#assert(size_of(Cell) == 16 && offset_of(Cell, date_kind) == 9)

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
cell_date_str :: #force_inline proc "contextless" (lo, n: u32, dk: tape.Date_Kind) -> Cell {
	return {val = {str = {lo = lo, n = n}}, kind = .String, date_kind = dk}
}

@(private)
Parsed_Row :: struct {
	cell_lo: u32,
	cell_n:  u32,
	row_num: u32, // 1-based worksheet row coordinate (for `--header-row` alignment on sparse sheets)
	hidden:  bool,
}

@(private)
Parsed_Formula :: struct {
	row_num:          u32,
	col:              u32, // 0-based physical OOXML column index
	text_lo:          u32,
	text_n:           u32,
	is_shared_master: bool,
	is_shared_slave:  bool,
	is_array_master:  bool,
	is_array_slave:   bool,
	missing_value:    bool,
}

@(private)
Parsed_Comment :: struct {
	row_num: u32,
	col:     u32, // 0-based physical OOXML column index
	text_lo: u32,
	text_n:  u32,
}

@(private)
Parsed_Merge :: struct {
	row_lo: u32,
	row_hi: u32,
	col_lo: u32,
	col_hi: u32,
	ref_lo: u32,
	ref_n:  u32,
}

@(private)
Parsed_Link :: struct {
	row_num: u32,
	col:     u32, // 0-based physical OOXML column index
	text_lo: u32,
	text_n:  u32,
}

@(private)
Raw_Hyperlink :: struct {
	row_lo, row_hi: u32,
	col_lo, col_hi: u32,
	rel_lo, rel_n:  u32,
	loc_lo, loc_n:  u32,
}

@(private)
Parsed_Sheet :: struct {
	name_lo:                u32,
	name_n:                 u32,
	target_lo:              u32,
	target_n:               u32,
	table_target_lo:        u32,
	table_target_n:         u32,
	table_totals_row_count: int,
	table_no_header_row:    bool, // Excel Table with `headerRowCount="0"` (use `table_columns` as virtual headers)
	table_columns:          [dynamic]Cell_Span,
	col_offset:             u32, // 0-based physical OOXML column offset (from --table / --range)
	col_limit:              u32, // 0 = unbounded, else max logical columns in slice
	row_lo_bound:           u32, // 0 = unbounded, else 1-based physical row floor
	row_hi_bound:           u32, // 0 = unbounded, else 1-based physical row ceiling
	rows:                   [dynamic]Parsed_Row,
	cells:                  [dynamic]Cell,
	hidden_cols:            [dynamic]u32, // sorted 0-based indices of hidden columns (empty when none)
	col_map:                [dynamic]u32, // logical col index -> 0-based physical OOXML col index (empty = identity + col_offset)
	formulas:               [dynamic]Parsed_Formula,
	comments:               [dynamic]Parsed_Comment,
	merges:                 [dynamic]Parsed_Merge,
	links:                  [dynamic]Parsed_Link,
	raw_hyperlinks:         [dynamic]Raw_Hyperlink,
	max_cols:               int,
	state:                  Sheet_State,
	has_hidden_rows:        bool,
}

@(private)
Parsed_Workbook :: struct {
	sheets:            [dynamic]Parsed_Sheet,
	strings:           [dynamic]u8,
	tolerated:         bool,
	date_1904:         bool,
	has_dates:                   bool, // a parsed cell carries a native date kind
	has_formulas:                bool, // a parsed cell carried a formula
	has_missing_cached_formulas: bool, // a parsed formula cell had no cached value and became null
	has_merges:                  bool, // a parsed sheet declared merged cell ranges
	has_styles:        bool, // a parsed cell carried a non-date style
	// A hidden blank row was seen but never materialized (leading blanks before the header in
	// headed mode, or trailing blanks dropped at sheet end); still counts as hidden content.
	has_hidden_blanks: bool,
	has_tables:        bool, // a parsed worksheet referenced Excel Tables (`<tableParts>`)
	has_defined_names: bool, // source workbook carried `<definedNames>` or `<table:named-expressions>`
	has_autofilter:    bool, // a parsed sheet carried `<autoFilter>` or filter-button `<table:database-range>`
	allocator:         runtime.Allocator,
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
parsed_sheet_destroy :: proc(s: ^Parsed_Sheet) {
	delete(s.rows)
	delete(s.cells)
	delete(s.table_columns)
	delete(s.hidden_cols)
	delete(s.col_map)
	delete(s.formulas)
	delete(s.comments)
	delete(s.merges)
	delete(s.links)
	delete(s.raw_hyperlinks)
	s^ = {}
}

// Maps logical (visible, sliced) 0-based column index `ci` to 0-based physical OOXML column index.
@(private)
sheet_phys_col :: #force_inline proc "contextless" (ps: ^Parsed_Sheet, ci: int) -> u32 #no_bounds_check {
	if ci >= 0 && ci < len(ps.col_map) {
		return ps.col_map[ci]
	}
	return ps.col_offset + u32(ci)
}

@(private)
workbook_destroy :: proc(wb: ^Parsed_Workbook) {
	if wb == nil {
		return
	}
	for &s in wb.sheets {
		parsed_sheet_destroy(&s)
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

// Decodes an Excel cell reference like "C2" or "AA15" into 0-based column index and 1-based row number.
@(private)
parse_cell_ref :: proc "contextless" (ref: string) -> (col: int, row: u64, ok: bool) #no_bounds_check {
	n := len(ref)
	if n < 2 {
		return 0, 0, false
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
			return 0, 0, false
		}
		acc = acc * 26 + int(c - 'A' + 1)
		i += 1
	}
	if i == 0 || i >= n {
		return 0, 0, false
	}
	racc := u64(0)
	for j in i ..< n {
		c := ref[j]
		if c < '0' || c > '9' {
			return 0, 0, false
		}
		d := u64(c - '0')
		if racc <= (max(u64) - d) / 10 {
			racc = racc * 10 + d
		} else {
			racc = max(u64)
		}
	}
	if racc == 0 {
		return 0, 0, false
	}
	col = acc - 1
	if col < 0 || col >= MAX_SHEET_COLS {
		return 0, 0, false
	}
	return col, racc, true
}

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

@(private)
Pending_Blank_Run :: struct {
	start:  u64,
	count:  u64,
	hidden: bool,
}

@(private)
Pending_Blank_Queue :: struct {
	runs:       [dynamic]Pending_Blank_Run,
	total:      u64,
	any_hidden: bool,
	overflow:   tape.Error,
}

@(private)
pending_blanks_make :: proc(allocator: runtime.Allocator) -> Pending_Blank_Queue {
	return {runs = make([dynamic]Pending_Blank_Run, allocator)}
}

@(private)
pending_blanks_destroy :: proc(q: ^Pending_Blank_Queue) {
	delete(q.runs)
	q^ = {}
}

@(private)
pending_blanks_clear :: proc(q: ^Pending_Blank_Queue) {
	clear(&q.runs)
	q.total = 0
	q.any_hidden = false
	q.overflow = nil
}

@(private = "file", require_results)
blank_rows_budget_err :: proc "contextless" (
	existing_rows: u64,
	pending_rows: u64,
	eff_cols: u64,
	node_cell_cap: u64,
	total_cells: u64,
	budget: tape.Budget,
) -> tape.Error {
	if pending_rows > u64(MAX_SHEET_ROWS) || existing_rows + pending_rows >= u64(MAX_SHEET_ROWS) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_cells > node_cell_cap || pending_rows > (node_cell_cap - total_cells) / eff_cols {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if budget.nodes > 0 && (pending_rows > u64(budget.nodes) + 1 || existing_rows + pending_rows > u64(budget.nodes) + 1) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if (existing_rows + pending_rows) * size_of(Parsed_Row) > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	return nil
}

// Enqueues deferred blank rows without materializing them. Adjacent contiguous runs with the same
// hidden flag coalesce; runs exceeding row/node/memory budgets collapse into `q.overflow` so
// trailing blank runs stay bounded and discard cleanly at sheet end, while any subsequent non-empty
// row surfaces the budget error on flush.
@(private, require_results)
pending_blanks_push :: proc(
	q: ^Pending_Blank_Queue,
	existing_rows: u64,
	start: u64,
	count: u64,
	hidden: bool,
	ps_max_cols: int,
	no_header: bool,
	node_cell_cap: u64,
	total_cells: u64,
	budget: tape.Budget,
) -> tape.Error {
	if count == 0 {
		return nil
	}
	if hidden {
		q.any_hidden = true
	}
	if q.overflow != nil {
		return nil
	}
	cap_rows := u64(MAX_SHEET_ROWS) + 1
	add := min(count, cap_rows)
	new_total := cap_rows if q.total > cap_rows - add else q.total + add

	min_eff_cols := u64(1) if no_header else max(u64(ps_max_cols), u64(1))
	if berr := blank_rows_budget_err(existing_rows, new_total, min_eff_cols, node_cell_cap, total_cells, budget); berr != nil {
		q.total = new_total
		q.overflow = berr
		clear(&q.runs)
		return nil
	}

	q.total = new_total
	if len(q.runs) > 0 {
		last := &q.runs[len(q.runs) - 1]
		if last.hidden == hidden && last.count <= max(u64) - last.start && last.start + last.count == start {
			last.count += count
			return nil
		}
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if (u64(len(q.runs)) + 1) * size_of(Pending_Blank_Run) > mem_limit {
		q.overflow = tape.Exceeded{at = 0, kind = .Memory}
		clear(&q.runs)
		return nil
	}
	append(&q.runs, Pending_Blank_Run{start = start, count = count, hidden = hidden}) or_return
	return nil
}

// Materializes deferred non-trailing empty rows into `ps` under node, memory, and step budgets.
// Trailing blank rows stay O(1) while interior blanks preserve row coordinates and hidden flags.
@(private, require_results)
flush_pending_blank_runs :: proc(
	ps: ^Parsed_Sheet,
	q: ^Pending_Blank_Queue,
	trim_n: int,
	no_header: bool,
	node_cell_cap: u64,
	total_cells: ^u64,
	budget: tape.Budget,
	steps: ^u64,
	step_limit: u64,
) -> tape.Error {
	if q.overflow != nil {
		return q.overflow
	}
	pend := q.total
	if pend == 0 {
		return nil
	}
	eff_cols := u64(1) if no_header else max(u64(ps.max_cols), u64(trim_n), u64(1))
	blank_rows_budget_err(u64(len(ps.rows)), pend, eff_cols, node_cell_cap, total_cells^, budget) or_return
	if step_limit > 0 {
		bump_steps(steps, step_limit, pend) or_return
	}
	old_n := len(ps.rows)
	new_n := old_n + int(pend)
	non_zero_resize(&ps.rows, new_n) or_return
	empty_lo := u32(len(ps.cells))
	dst_i := old_n
	for run in q.runs {
		for k in u64(0) ..< run.count {
			num := run.start + k if k <= max(u64) - run.start else max(u64)
			ps.rows[dst_i] = {cell_lo = empty_lo, cell_n = 0, row_num = u32(min(num, u64(max(u32)))), hidden = run.hidden}
			dst_i += 1
		}
	}
	if q.any_hidden {
		ps.has_hidden_rows = true
	}
	total_cells^ += pend * eff_cols
	pending_blanks_clear(q)
	return nil
}

// Formats a header cell to text. Requires `len(scratch) >= 40`.
@(private)
sheet_virtual_header_text :: proc "contextless" (wb: ^Parsed_Workbook, ps: ^Parsed_Sheet, col: int, scratch: []u8) -> string {
	if col >= 0 && col < len(ps.table_columns) {
		sp := ps.table_columns[col]
		if sp.n > 0 {
			return wb_str(wb, sp.lo, sp.n)
		}
	}
	return col_index_to_letters(col, scratch)
}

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
