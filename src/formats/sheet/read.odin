package sheet

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Top-level readers for XLSX and ODS (`detect`, `validate`, `build`, `scan`, `find`)
// and workbook constraint validation + footprint estimation.

// Inspects a ZIP archive's entries to distinguish `.xlsx` from `.ods`.
@(require_results)
detect :: proc(src: []u8, allocator := context.allocator) -> (spec: Spec, ok: bool) {
	if len(src) < 22 || src[0] != 'P' || src[1] != 'K' || src[2] != 0x03 || src[3] != 0x04 {
		return {}, false
	}
	z, zerr := zip_open(src, {}, allocator)
	if zerr != nil {
		return {}, false
	}
	defer zip_destroy(&z)

	if mt_entry, has_mt := zip_find(&z, "mimetype"); has_mt {
		if _, has_content := zip_find(&z, "content.xml"); has_content {
			buf := make([dynamic]u8, allocator)
			defer delete(buf)
			inflated := u64(0)
			if mt_bytes, merr := zip_extract(&z, mt_entry, &buf, {}, &inflated, allocator); merr == nil && string(mt_bytes) == ODS_MIMETYPE {
				if validate(src, .Ods, {}, allocator) == nil {
					return .Ods, true
				}
			}
		}
	}
	if _, has_ct := zip_find(&z, "[Content_Types].xml"); has_ct {
		if _, has_wb := zip_find(&z, "xl/workbook.xml"); has_wb {
			if _, has_rels := zip_find(&z, "xl/_rels/workbook.xml.rels"); has_rels {
				if validate(src, .Xlsx, {}, allocator) == nil {
					return .Xlsx, true
				}
			}
		}
	}
	return {}, false
}

// Inspects a spreadsheet archive's ZIP central directory to detect VBA macros or
// workbook extras (drawings, charts, pivots, tables, external links, threaded comments,
// media, or ODS scripts/embedded objects) that a full rewrite (`fmt -i`) would strip.
lossy_extras :: proc(src: []u8, spec: Spec, allocator := context.allocator) -> (has_vba, has_extras: bool) {
	if len(src) < 22 || src[0] != 'P' || src[1] != 'K' {
		return false, false
	}
	z, zerr := zip_open(src, {}, allocator)
	if zerr != nil {
		return false, false
	}
	defer zip_destroy(&z)

	for &entry in z.entries {
		name := entry.name
		switch spec {
		case .Xlsx:
			if name == "xl/vbaProject.bin" {
				has_vba = true
				has_extras = true
			} else if strings.has_prefix(name, "xl/drawings/") ||
				strings.has_prefix(name, "xl/charts/") ||
				strings.has_prefix(name, "xl/pivotTables/") ||
				strings.has_prefix(name, "xl/tables/") ||
				strings.has_prefix(name, "xl/externalLinks/") ||
				strings.has_prefix(name, "xl/threadedComments/") ||
				strings.has_prefix(name, "xl/media/") {
				has_extras = true
			}
		case .Ods:
			if strings.has_prefix(name, "Basic/") ||
				strings.has_prefix(name, "Pictures/") ||
				strings.has_prefix(name, "Object ") {
				has_extras = true
			}
		}
		if has_vba && has_extras { break }
	}
	return has_vba, has_extras
}

@(private, require_results)
parse_workbook :: proc(src: []u8, spec: Spec, opts: Options, wb: ^Parsed_Workbook, allocator: runtime.Allocator) -> tape.Error {
	sopts := sheet_opts_of(opts)
	if sopts.all_sheets && (sopts.sheet != "" || sopts.selector != .Sheet) {
		return tape.Bad_Option{"sheet"}
	}
	if spec == .Ods && sopts.selector == .Table {
		return tape.Bad_Option{"sheet"}
	}
	switch spec {
	case .Xlsx: xlsx_parse(src, opts, wb, allocator) or_return
	case .Ods:  ods_parse(src, opts, wb, allocator) or_return
	case: return tape.Bad_Option{"spec"}
	}
	apply_fill_merged(wb, sopts, opts.budget) or_return
	apply_hidden_filters(wb, sopts) or_return
	// An explicit single-sheet read whose only sheet was skipped as hidden is refused, not emptied.
	if !sopts.all_sheets && len(wb.sheets) == 0 {
		return fault_at(0, .Sheet_Not_Found)
	}
	return nil
}

// Propagates the top-left cell value of each merged range into empty covered cells when
// `.Fill_Merged` is set. Runs before hidden-row/column filtering so physical coordinates match.
@(private, require_results)
apply_fill_merged :: proc(wb: ^Parsed_Workbook, sopts: Sheet_Options, budget: tape.Budget) -> (err: tape.Error) {
	if .Fill_Merged not_in sopts.flags {
		return nil
	}
	node_cell_cap := DEFAULT_MAX_CELLS
	if budget.nodes > 0 {
		node_cell_cap = min(node_cell_cap, u64(budget.nodes))
	}
	mem_limit := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	total_cells := u64(0)
	a := wb.allocator
	for &ps in wb.sheets {
		if len(ps.merges) == 0 || len(ps.rows) == 0 {
			continue
		}
		Merge_Val :: struct {
			m:    Parsed_Merge,
			cell: Cell,
		}
		active := make([dynamic]Merge_Val, 0, len(ps.merges), a)
		defer delete(active)

		find_row_idx :: proc "contextless" (rows: []Parsed_Row, row_num: u32) -> (idx: int, ok: bool) {
			lo, hi := 0, len(rows)
			for lo < hi {
				mid := lo + (hi - lo) / 2
				if rows[mid].row_num < row_num {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			if lo < len(rows) && rows[lo].row_num == row_num {
				return lo, true
			}
			return -1, false
		}

		for m in ps.merges {
			if m.row_lo == m.row_hi && m.col_lo == m.col_hi { continue }
			ri, rok := find_row_idx(ps.rows[:], m.row_lo)
			if !rok { continue }
			if m.col_lo < ps.col_offset { continue }
			c0 := int(m.col_lo - ps.col_offset)
			r0 := ps.rows[ri]
			if c0 >= int(r0.cell_n) { continue }
			tc := ps.cells[r0.cell_lo + u32(c0)]
			if tc.kind == .Empty { continue }
			append(&active, Merge_Val{m = m, cell = tc}) or_return
		}
		if len(active) == 0 {
			continue
		}

		new_cells := make([dynamic]Cell, 0, len(ps.cells), a)
		defer if err != nil { delete(new_cells) }
		row_buf := make([dynamic]Cell, a)
		defer delete(row_buf)

		new_max := 0
		for &row in ps.rows {
			clear(&row_buf)
			orig := ps.cells[row.cell_lo:][:row.cell_n]
			append(&row_buf, ..orig) or_return
			for mv in active {
				if row.row_num < mv.m.row_lo || row.row_num > mv.m.row_hi { continue }
				c_lo := int(mv.m.col_lo) - int(ps.col_offset)
				c_hi := int(mv.m.col_hi) - int(ps.col_offset)
				if c_hi < 0 { continue }
				if c_lo < 0 { c_lo = 0 }
				if ps.col_limit > 0 && c_hi >= int(ps.col_limit) {
					c_hi = int(ps.col_limit) - 1
				}
				if c_hi >= MAX_SHEET_COLS {
					c_hi = MAX_SHEET_COLS - 1
				}
				if c_hi < c_lo { continue }
				if c_hi + 1 > len(row_buf) {
					need := u64(c_hi + 1)
					if need > node_cell_cap || need > mem_limit / size_of(Cell) {
						return tape.Exceeded{at = 0, kind = .Memory if need > mem_limit / size_of(Cell) else .Nodes}
					}
					old_n := len(row_buf)
					resize(&row_buf, c_hi + 1) or_return
					for k in old_n ..< len(row_buf) {
						row_buf[k] = {kind = .Empty}
					}
				}
				for ci in c_lo ..= c_hi {
					if row_buf[ci].kind == .Empty {
						row_buf[ci] = mv.cell
					}
				}
			}
			for len(row_buf) > 0 && row_buf[len(row_buf) - 1].kind == .Empty {
				pop(&row_buf)
			}
			new_lo := u32(len(new_cells))
			if len(row_buf) > 0 {
				rn := u64(len(row_buf))
				if rn > node_cell_cap || total_cells > node_cell_cap - rn {
					return tape.Exceeded{at = 0, kind = .Nodes}
				}
				if (u64(len(new_cells)) + rn) * size_of(Cell) > mem_limit {
					return tape.Exceeded{at = 0, kind = .Memory}
				}
				append(&new_cells, ..row_buf[:]) or_return
				total_cells += rn
			}
			row.cell_lo = new_lo
			row.cell_n = u32(len(row_buf))
			if int(row.cell_n) > new_max {
				new_max = int(row.cell_n)
			}
		}
		delete(ps.cells)
		ps.cells = new_cells
		ps.max_cols = new_max
	}
	return nil
}

// Applies the read-only `Skip_Hidden_*` sheet options to a freshly parsed workbook in place:
// hidden sheets, rows, and columns are removed (column cells are compacted left) so every later
// stage (footprint, tape build, records) sees exactly the visible workbook the caller asked for.
@(private, require_results)
apply_hidden_filters :: proc(wb: ^Parsed_Workbook, sopts: Sheet_Options) -> (err: tape.Error) {
	if sopts.flags == {} {
		return nil
	}
	a := wb.allocator
	if .Skip_Hidden_Sheets in sopts.flags {
		w := 0
		for r_i in 0 ..< len(wb.sheets) {
			if wb.sheets[r_i].state != .Visible {
				parsed_sheet_destroy(&wb.sheets[r_i])
				continue
			}
			if w != r_i {
				wb.sheets[w] = wb.sheets[r_i]
			}
			w += 1
		}
		resize(&wb.sheets, w) or_return
	}
	if .Skip_Hidden_Rows in sopts.flags {
		wb.has_hidden_blanks = false // unmaterialized hidden blanks are skipped with the rows
	}
	for &ps in wb.sheets {
		if .Skip_Hidden_Rows in sopts.flags && ps.has_hidden_rows {
			w := 0
			for r_i in 0 ..< len(ps.rows) {
				if ps.rows[r_i].hidden {
					continue
				}
				if w != r_i {
					ps.rows[w] = ps.rows[r_i]
				}
				w += 1
			}
			resize(&ps.rows, w) or_return
			ps.has_hidden_rows = false
		}
		if .Skip_Hidden_Cols in sopts.flags && len(ps.hidden_cols) > 0 {
			new_cells := make([dynamic]Cell, a)
			defer if err != nil {
				delete(new_cells)
			}
			// Build logical->physical column map before clearing `ps.hidden_cols`.
			clear(&ps.col_map)
			full_w := max(ps.max_cols, int(ps.col_limit))
			hi_map := 0
			hidden_slice := ps.hidden_cols[:]
			for orig_ci in 0 ..< full_w {
				for hi_map < len(hidden_slice) && hidden_slice[hi_map] < u32(orig_ci) {
					hi_map += 1
				}
				if hi_map < len(hidden_slice) && hidden_slice[hi_map] == u32(orig_ci) {
					continue
				}
				append(&ps.col_map, ps.col_offset + u32(orig_ci)) or_return
			}

			new_max := 0
			for &row in ps.rows {
				cells := ps.cells[row.cell_lo:][:row.cell_n]
				new_lo := u32(len(new_cells))
				hi := 0
				hidden := ps.hidden_cols[:]
				for ci in 0 ..< len(cells) {
					for hi < len(hidden) && hidden[hi] < u32(ci) {
						hi += 1
					}
					if hi < len(hidden) && hidden[hi] == u32(ci) {
						continue
					}
					append(&new_cells, cells[ci]) or_return
				}
				for len(new_cells) > int(new_lo) && new_cells[len(new_cells) - 1].kind == .Empty {
					pop(&new_cells)
				}
				row.cell_lo = new_lo
				row.cell_n = u32(len(new_cells)) - new_lo
				if int(row.cell_n) > new_max {
					new_max = int(row.cell_n)
				}
			}
			delete(ps.cells)
			ps.cells = new_cells
			ps.max_cols = new_max
			clear(&ps.hidden_cols)
		}
	}
	// Recompute `has_missing_cached_formulas` against surviving rows/cols when hidden filtering ran.
	if wb.has_missing_cached_formulas && ((.Skip_Hidden_Rows in sopts.flags) || (.Skip_Hidden_Cols in sopts.flags)) {
		any_missing := false
		for &ps in wb.sheets {
			if len(ps.formulas) == 0 { continue }
			for pf in ps.formulas {
				if !pf.missing_value { continue }
				// Check row survived.
				row_ok := false
				for r in ps.rows {
					if r.row_num == pf.row_num { row_ok = true; break }
				}
				if !row_ok { continue }
				// Check col survived when col_map was built.
				if len(ps.col_map) > 0 {
					col_ok := false
					for phys in ps.col_map {
						if phys == pf.col { col_ok = true; break }
					}
					if !col_ok { continue }
				}
				any_missing = true
				break
			}
			if any_missing { break }
		}
		wb.has_missing_cached_formulas = any_missing
	}
	return nil
}

// Resolves the header row of a sheet: the row index holding the header (or, when `header_row`
// names an absent worksheet row, the first row after it with `virtual` set — an empty header
// whose names are column letters), and the index of the first data row.
@(private)
sheet_data_rows :: proc "contextless" (ps: ^Parsed_Sheet, header_row: u16) -> (hdr_idx: int, data_start: int, virtual: bool) {
	if header_row == 0 {
		if ps.table_no_header_row {
			return 0, 0, true
		}
		return 0, 1, false
	}
	want := u32(header_row)
	for row, i in ps.rows {
		if row.row_num == want {
			return i, i + 1, false
		}
		if row.row_num > want {
			return i, i, true
		}
	}
	return len(ps.rows), len(ps.rows), true
}

// First row index a headerless read emits: rows before a requested `--header-row` are dropped.
@(private)
sheet_no_header_start :: proc "contextless" (ps: ^Parsed_Sheet, header_row: u16) -> int {
	if header_row == 0 {
		return 0
	}
	hdr_idx, _, _ := sheet_data_rows(ps, header_row)
	return hdr_idx
}

// Widest row (in cells) at or after `from_idx`; the effective headed-table width.
@(private)
sheet_effective_width :: proc "contextless" (ps: ^Parsed_Sheet, from_idx: int) -> int {
	width := 0
	start := max(from_idx, 0)
	for i in start ..< len(ps.rows) {
		if int(ps.rows[i].cell_n) > width {
			width = int(ps.rows[i].cell_n)
		}
	}
	return width
}

// Whether any sheet still carries hidden sheets, rows, or columns (after `Skip_Hidden_*` filters).
@(private)
workbook_has_hidden :: proc "contextless" (wb: ^Parsed_Workbook) -> bool {
	if wb.has_hidden_blanks {
		return true
	}
	for &ps in wb.sheets {
		if ps.state != .Visible || len(ps.hidden_cols) > 0 || ps.has_hidden_rows {
			return true
		}
	}
	return false
}

@(private)
string_spelling :: #force_inline proc "contextless" (wb: ^Parsed_Workbook, s: string) -> u16 {
	if wb.tolerated && !utf8.valid_string(s) {
		return tape.SPELLING_DECODE | tape.SPELLING_LAX
	}
	return 0
}

@(private = "file", require_results)
check_sheet_dup_headers :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	header_row: u16,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	hdr_idx, _, virtual := sheet_data_rows(ps, header_row)
	if virtual || hdr_idx >= len(ps.rows) {
		return nil
	}
	ncols := sheet_effective_width(ps, hdr_idx)
	if ncols <= 1 {
		return nil
	}
	row0 := ps.rows[hdr_idx]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	hdr_scratch: [64]u8

	total_bytes := 0
	for ci in 0 ..< ncols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		h := cell_header_text(wb, c, ci, hdr_scratch[:])
		total_bytes += len(h)
	}

	hdr_buf, berr := make([]u8, max(total_bytes, 1), allocator)
	if berr != nil { return berr }
	defer delete(hdr_buf, allocator)

	seen, merr := make(map[string]struct{}, ncols, allocator)
	if merr != nil { return merr }
	defer delete(seen)

	pos := 0
	for ci in 0 ..< ncols {
		if step_limit > 0 {
			bump_steps(steps, step_limit) or_return
		}
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		h := cell_header_text(wb, c, ci, hdr_scratch[:])
		copy(hdr_buf[pos:], h)
		key := string(hdr_buf[pos:pos + len(h)])
		pos += len(h)
		if key in seen {
			return fault_at(0, .Duplicate_Key)
		}
		seen[key] = {}
	}
	return nil
}

@(private)
cell_slab_bytes :: #force_inline proc "contextless" (c: Cell) -> u64 {
	switch c.kind {
	case .Empty, .Bool:
		return 0
	case .Int, .Float:
		return 8
	case .String:
		return u64(c.val.str.n)
	}
	return 0
}

// Slab bytes the resolved header names occupy: real header-row texts, or column letters for a
// virtual (absent) header row.
@(private)
sheet_header_slab_bytes :: proc "contextless" (wb: ^Parsed_Workbook, ps: ^Parsed_Sheet, hdr_idx: int, virtual: bool, width: int) -> u64 {
	hdr_scratch: [64]u8
	total := u64(0)
	if virtual {
		col_buf: [64]u8
		for ci in 0 ..< width {
			total += u64(len(sheet_virtual_header_text(wb, ps, ci, col_buf[:])))
		}
		return total
	}
	row0 := ps.rows[hdr_idx]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< width {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		h := cell_header_text(wb, c, ci, hdr_scratch[:])
		total += u64(len(h))
	}
	return total
}

@(private = "file")
estimate_document_footprint :: proc "contextless" (wb: ^Parsed_Workbook, sopts: Sheet_Options) -> (total_nodes: u64, total_slab: u64) {
	if sopts.all_sheets {
		total_nodes = 1
		for &ps in wb.sheets {
			has_facts := len(ps.formulas) > 0 || len(ps.comments) > 0 || len(ps.merges) > 0 || len(ps.links) > 0
			total_nodes += 2 // sheet key + sheet array
			total_slab += u64(ps.name_n)
			if sopts.no_header {
				start := sheet_no_header_start(&ps, sopts.header_row)
				for r in ps.rows[start:] {
					total_nodes += 1 + u64(r.cell_n)
					rcells := ps.cells[r.cell_lo:][:r.cell_n]
					for c, ci in rcells {
						total_slab += cell_slab_bytes(c)
						if has_facts {
							total_slab += cell_facts_slab_bytes(&ps, r.row_num, sheet_phys_col(&ps, ci))
						}
					}
				}
			} else {
				hdr_idx, data_start, virtual := sheet_data_rows(&ps, sopts.header_row)
				if data_start < len(ps.rows) {
					ncols := sheet_effective_width(&ps, hdr_idx)
					nrows := u64(len(ps.rows) - data_start)
					total_nodes += nrows * (1 + 2 * u64(ncols))
					total_slab += sheet_header_slab_bytes(wb, &ps, hdr_idx, virtual, ncols)
					for r in ps.rows[data_start:] {
						rcells := ps.cells[r.cell_lo:][:r.cell_n]
						limit := min(len(rcells), ncols)
						for ci in 0 ..< limit {
							total_slab += cell_slab_bytes(rcells[ci])
						}
						if has_facts {
							for ci in 0 ..< ncols {
								total_slab += cell_facts_slab_bytes(&ps, r.row_num, sheet_phys_col(&ps, ci))
							}
						}
					}
				}
			}
		}
		return total_nodes, total_slab
	}
	if len(wb.sheets) == 0 {
		return 1, 0
	}
	ps := &wb.sheets[0]
	has_facts := len(ps.formulas) > 0 || len(ps.comments) > 0 || len(ps.merges) > 0 || len(ps.links) > 0
	if sopts.no_header {
		total_nodes = 1
		start := sheet_no_header_start(ps, sopts.header_row)
		for r in ps.rows[start:] {
			total_nodes += 1 + u64(r.cell_n)
			rcells := ps.cells[r.cell_lo:][:r.cell_n]
			for c, ci in rcells {
				total_slab += cell_slab_bytes(c)
				if has_facts {
					total_slab += cell_facts_slab_bytes(ps, r.row_num, sheet_phys_col(ps, ci))
				}
			}
		}
		return total_nodes, total_slab
	}
	hdr_idx, data_start, virtual := sheet_data_rows(ps, sopts.header_row)
	if data_start >= len(ps.rows) {
		return 1, 0
	}
	ncols := sheet_effective_width(ps, hdr_idx)
	nrows := u64(len(ps.rows) - data_start)
	total_nodes = 1 + nrows * (1 + u64(ncols))
	total_slab = sheet_header_slab_bytes(wb, ps, hdr_idx, virtual, ncols)
	for r in ps.rows[data_start:] {
		rcells := ps.cells[r.cell_lo:][:r.cell_n]
		limit := min(len(rcells), ncols)
		for ci in 0 ..< limit {
			total_slab += cell_slab_bytes(rcells[ci])
		}
		if has_facts {
			for ci in 0 ..< ncols {
				total_slab += cell_facts_slab_bytes(ps, r.row_num, sheet_phys_col(ps, ci))
			}
		}
	}
	return total_nodes, total_slab
}

@(private, require_results)
validate_workbook_constraints :: proc(
	wb: ^Parsed_Workbook,
	opts: Options,
	allocator: runtime.Allocator,
) -> (total_nodes: u64, total_slab: u64, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	max_depth := tape.read_depth(opts)
	need_depth := u64(3) if sopts.all_sheets else u64(2)
	if need_depth > max_depth {
		return 0, 0, tape.Exceeded{at = 0, kind = .Depth}
	}

	// Reject duplicate sheet names and header keys when `opts.dups == .Refuse`.
	if opts.dups == .Refuse {
		steps := u64(0)
		step_limit := opts.budget.steps
		if sopts.all_sheets && len(wb.sheets) > 1 {
			seen_sheets, serr := make(map[string]struct{}, len(wb.sheets), allocator)
			if serr != nil { return 0, 0, serr }
			defer delete(seen_sheets)
			for &ps in wb.sheets {
				if step_limit > 0 {
					bump_steps(&steps, step_limit) or_return
				}
				nm := wb_str(wb, ps.name_lo, ps.name_n)
				if nm in seen_sheets {
					return 0, 0, fault_at(0, .Duplicate_Key)
				}
				seen_sheets[nm] = {}
			}
		}
		if !sopts.no_header {
			for &ps in wb.sheets {
				check_sheet_dup_headers(wb, &ps, sopts.header_row, &steps, step_limit, allocator) or_return
			}
		}
	}

	// Sort/dedupe per-sheet facts before exact footprint estimation.
	for &ps in wb.sheets {
		sort_sheet_facts(&ps)
	}

	// Check node-count and slab memory budgets.
	total_nodes, total_slab = estimate_document_footprint(wb, sopts)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes > max_nodes || total_nodes > u64(max(int)) / size_of(tape.Node) {
		return 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_slab > u64(max(u32)) {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	mem_cap := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	nodes_bytes := total_nodes * size_of(tape.Node)
	if nodes_bytes > mem_cap || total_slab > mem_cap - nodes_bytes {
		return 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	return total_nodes, total_slab, nil
}

// Validates an XLSX or ODS archive without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Xlsx, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return e }
	if !tape.validate_dups(f, opts) { return tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return tape.Bad_Option{"pieces"} }

	wb: Parsed_Workbook
	workbook_init(&wb, allocator)
	defer workbook_destroy(&wb)

	parse_workbook(src, spec, opts, &wb, allocator) or_return
	_, _, err := validate_workbook_constraints(&wb, opts, allocator)
	return err
}

@(private, require_results)
build_internal :: proc(src: []u8, spec := Spec.Xlsx, opts := Options{}, allocator := context.allocator, attach_map := true) -> (doc: tape.Document, err: tape.Error) {
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	wb: Parsed_Workbook
	workbook_init(&wb, allocator)
	defer workbook_destroy(&wb)

	parse_workbook(src, spec, opts, &wb, allocator) or_return
	return build_from_workbook(&wb, f, opts, src if attach_map else nil, allocator)
}

// Builds a `tape.Document` from an XLSX or ODS workbook.
@(require_results)
build :: proc(src: []u8, spec := Spec.Xlsx, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	return build_internal(src, spec, opts, allocator, attach_map = true)
}

// Demand-driven scan returning a `tape.Document` with `Partial` answers.
@(require_results)
scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.Xlsx,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	_ = read
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if !tape.path_dups(f, opts) { return {}, tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	doc = build(src, spec, opts, allocator) or_return
	defer if err != nil { tape.destroy(&doc) }

	if demand != nil && len(demand.paths) > 0 {
		qdoc := ops_build.query(tape.Reader{doc = &doc}, demand, opts, allocator) or_return
		doc.partial = qdoc.partial
		qdoc.partial = nil
		tape.destroy(&qdoc)
	}
	return doc, nil
}

// Path lookup over a spreadsheet archive. Returns `.Found` for root (`len(path) == 0`) and
// null/bool scalars, `.Missing`/`.Wrong_Kind` when absent or mismatched, and `.Not_Addressable`
// for compressed string/number/container spans that have no raw source offset inside the ZIP.
@(require_results)
find :: proc(
	src: []u8,
	path: []tape.Step,
	spec := Spec.Xlsx,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	_ = read
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if !tape.path_dups(f, opts) { return {}, tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	doc := build_internal(src, spec, opts, allocator, attach_map = false) or_return
	defer tape.destroy(&doc)

	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = doc.nodes[0].kind, outcome = .Found}, nil
	}

	dups := tape.read_dups(f, opts.dups)
	r := tape.Reader{doc = &doc}
	cur := tape.ROOT
	for step in path {
		cur_kind := doc.nodes[cur].kind
		switch s in step {
		case tape.Index:
			if cur_kind != .Array {
				return {kind = cur_kind, outcome = .Wrong_Kind}, nil
			}
			arr_len, _, lerr := tape.length(r, cur, allocator)
			if lerr != nil {
				return {}, lerr
			}
			resolved, rok := tape.index_in(i64(s), u64(arr_len))
			if !rok {
				return {outcome = .Missing}, nil
			}
			next_n, pres := tape.element(r, cur, int(resolved))
			if pres != .Found {
				return {outcome = .Missing}, nil
			}
			cur = next_n
		case tape.All:
			if cur_kind != .Array {
				return {kind = cur_kind, outcome = .Wrong_Kind}, nil
			}
			next_n, pres := tape.element(r, cur, 0)
			if pres != .Found {
				return {outcome = .Missing}, nil
			}
			cur = next_n
		case tape.Name:
			if cur_kind != .Object {
				return {kind = cur_kind, outcome = .Wrong_Kind}, nil
			}
			next_n, pres := tape.member(r, cur, string(s), dups)
			if pres != .Found {
				return {outcome = .Missing}, nil
			}
			cur = next_n
		case tape.Slice, tape.Descend:
			return {}, fault_at(0, .Not_Addressable)
		}
	}

	k := doc.nodes[cur].kind
	if k == .Null || k == .True || k == .False {
		return {lo = 0, hi = 0, kind = k, outcome = .Found}, nil
	}
	return {}, fault_at(0, .Not_Addressable)
}
