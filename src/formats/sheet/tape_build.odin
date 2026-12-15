package sheet

import "base:intrinsics"
import "base:runtime"
import base_sort "stury:lib/base/sort"
import "stury:lib/core/tape"

// Tape `Document` materialization from `Parsed_Workbook` with direct pre-sized slab allocation.

@(private)
slab_write_bytes :: #force_inline proc "contextless" (slab: []u8, pos: ^u64, b: []u8) -> u64 #no_bounds_check {
	lo := pos^
	if len(b) > 0 {
		copy(slab[lo:], b)
		pos^ = lo + u64(len(b))
	}
	return lo
}

// Writes `cell` directly into pre-allocated `slab` at `pos^` (invariant: `slab` was sized by `estimate_document_footprint`).
@(private)
cell_to_node_slab :: #force_inline proc "contextless" (wb: ^Parsed_Workbook, cell: Cell, slab: []u8, pos: ^u64) -> tape.Node #no_bounds_check {
	switch cell.kind {
	case .Empty:
		return {kind = .Null, role = .Value}
	case .Bool:
		return {kind = .True if cell.val.b else .False, role = .Value}
	case .Int:
		lo := pos^
		intrinsics.unaligned_store((^i64le)(raw_data(slab)[lo:]), i64le(cell.val.i))
		pos^ = lo + 8
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_I64}
	case .Float:
		lo := pos^
		intrinsics.unaligned_store((^u64le)(raw_data(slab)[lo:]), u64le(transmute(u64)cell.val.f))
		pos^ = lo + 8
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_F64}
	case .String:
		s := wb_str(wb, cell.val.str.lo, cell.val.str.n)
		lo := slab_write_bytes(slab, pos, transmute([]u8)s)
		spelling := string_spelling(wb, s)
		if cell.date_kind != .None {
			spelling |= tape.date_bits(cell.date_kind)
		}
		return {lo = lo, n = u32(len(s)), kind = .String, role = .Value, spelling = spelling}
	}
	return {kind = .Null, role = .Value}
}

// Document flags + `present` additions describing a parsed workbook: native dates, and the
// value-only extras (formulas, merges, styles, hidden content) a spreadsheet write drops.
@(private)
workbook_doc_flags :: proc "contextless" (wb: ^Parsed_Workbook) -> (flags: tape.Doc_Flags, present: tape.Facts) {
	if wb.tolerated {
		flags += {.Tolerated}
	}
	if wb.has_dates {
		flags += {.Dates}
		present += {.Tag}
	}
	if wb.has_formulas {
		flags += {.Formulas}
	}
	if wb.has_missing_cached_formulas {
		flags += {.Missing_Cached_Formulas}
	}
	if wb.has_merges {
		flags += {.Merged_Cells}
	}
	if wb.has_styles {
		flags += {.Styled_Cells}
	}
	if workbook_has_hidden(wb) {
		flags += {.Hidden_Content}
	}
	if wb.has_tables {
		flags += {.Tables}
	}
	if wb.has_defined_names {
		flags += {.Defined_Names}
	}
	if wb.has_autofilter {
		flags += {.Auto_Filter}
	}
	return flags, present
}

// Sorts sparse per-sheet fact side tables by `(row_num, col)` for O(log N) lookup during tape emission,
// deduplicating any repeated `(row_num, col)` formula records (e.g. CSE array slave overlapping an explicit `<f>`).
@(private)
sort_sheet_facts :: proc(ps: ^Parsed_Sheet) {
	if len(ps.formulas) > 1 {
		base_sort.by(ps.formulas[:], proc(a, b: Parsed_Formula) -> bool {
			if a.row_num != b.row_num { return a.row_num < b.row_num }
			if a.col != b.col { return a.col < b.col }
			am := a.is_shared_master || a.is_array_master
			bm := b.is_shared_master || b.is_array_master
			if am != bm { return am }
			return a.text_n > b.text_n
		})
		w := 0
		for i in 0 ..< len(ps.formulas) {
			if w == 0 || ps.formulas[w - 1].row_num != ps.formulas[i].row_num || ps.formulas[w - 1].col != ps.formulas[i].col {
				ps.formulas[w] = ps.formulas[i]
				w += 1
			}
		}
		non_zero_resize(&ps.formulas, w)
	}
	if len(ps.comments) > 1 {
		base_sort.by(ps.comments[:], proc(a, b: Parsed_Comment) -> bool {
			return a.row_num < b.row_num || (a.row_num == b.row_num && a.col < b.col)
		})
	}
	if len(ps.merges) > 1 {
		base_sort.by(ps.merges[:], proc(a, b: Parsed_Merge) -> bool {
			return a.row_lo < b.row_lo || (a.row_lo == b.row_lo && a.col_lo < b.col_lo)
		})
	}
	if len(ps.links) > 1 {
		base_sort.by(ps.links[:], proc(a, b: Parsed_Link) -> bool {
			return a.row_num < b.row_num || (a.row_num == b.row_num && a.col < b.col)
		})
	}
}

@(private)
cell_facts_slab_bytes :: proc "contextless" (ps: ^Parsed_Sheet, row_num, phys_col: u32) -> (bytes: u64) {
	if len(ps.formulas) > 0 {
		lo, hi := 0, len(ps.formulas)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			f := ps.formulas[mid]
			if f.row_num < row_num || (f.row_num == row_num && f.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.formulas) && ps.formulas[lo].row_num == row_num && ps.formulas[lo].col == phys_col {
			bytes += u64(ps.formulas[lo].text_n)
		}
	}
	if len(ps.comments) > 0 {
		lo, hi := 0, len(ps.comments)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			c := ps.comments[mid]
			if c.row_num < row_num || (c.row_num == row_num && c.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		for lo < len(ps.comments) && ps.comments[lo].row_num == row_num && ps.comments[lo].col == phys_col {
			bytes += u64(ps.comments[lo].text_n)
			lo += 1
		}
	}
	if len(ps.merges) > 0 {
		lo, hi := 0, len(ps.merges)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			m := ps.merges[mid]
			if m.row_lo < row_num || (m.row_lo == row_num && m.col_lo < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.merges) && ps.merges[lo].row_lo == row_num && ps.merges[lo].col_lo == phys_col {
			bytes += u64(ps.merges[lo].ref_n)
		}
	}
	if len(ps.links) > 0 {
		lo, hi := 0, len(ps.links)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			l := ps.links[mid]
			if l.row_num < row_num || (l.row_num == row_num && l.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.links) && ps.links[lo].row_num == row_num && ps.links[lo].col == phys_col {
			bytes += u64(ps.links[lo].text_n)
		}
	}
	return bytes
}

@(private, require_results)
append_cell_facts :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	row_num: u32,
	phys_col: u32,
	cell_node: tape.Node_Index,
	slab: []u8,
	slab_pos: ^u64,
	facts: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
) -> runtime.Allocator_Error {
	if len(ps.formulas) == 0 && len(ps.comments) == 0 && len(ps.merges) == 0 && len(ps.links) == 0 {
		return nil
	}
	if len(ps.formulas) > 0 {
		lo, hi := 0, len(ps.formulas)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			f := ps.formulas[mid]
			if f.row_num < row_num || (f.row_num == row_num && f.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.formulas) && ps.formulas[lo].row_num == row_num && ps.formulas[lo].col == phys_col {
			f := ps.formulas[lo]
			if f.text_n > 0 {
				txt := wb_str(wb, f.text_lo, f.text_n)
				flo := slab_write_bytes(slab, slab_pos, transmute([]u8)txt)
				append(facts, tape.Fact{lo = flo, node = cell_node, n = f.text_n, kind = .Formula}) or_return
				present^ += {.Formula}
			}
		}
	}
	if len(ps.comments) > 0 {
		lo, hi := 0, len(ps.comments)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			c := ps.comments[mid]
			if c.row_num < row_num || (c.row_num == row_num && c.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		for lo < len(ps.comments) && ps.comments[lo].row_num == row_num && ps.comments[lo].col == phys_col {
			c := ps.comments[lo]
			if c.text_n > 0 {
				txt := wb_str(wb, c.text_lo, c.text_n)
				clo := slab_write_bytes(slab, slab_pos, transmute([]u8)txt)
				append(facts, tape.Fact{lo = clo, node = cell_node, n = c.text_n, kind = .Comment}) or_return
				present^ += {.Comment}
			}
			lo += 1
		}
	}
	if len(ps.merges) > 0 {
		lo, hi := 0, len(ps.merges)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			m := ps.merges[mid]
			if m.row_lo < row_num || (m.row_lo == row_num && m.col_lo < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.merges) && ps.merges[lo].row_lo == row_num && ps.merges[lo].col_lo == phys_col {
			m := ps.merges[lo]
			if m.ref_n > 0 {
				txt := wb_str(wb, m.ref_lo, m.ref_n)
				mlo := slab_write_bytes(slab, slab_pos, transmute([]u8)txt)
				append(facts, tape.Fact{lo = mlo, node = cell_node, n = m.ref_n, kind = .Merge}) or_return
				present^ += {.Merge}
			}
		}
	}
	if len(ps.links) > 0 {
		lo, hi := 0, len(ps.links)
		for lo < hi {
			mid := lo + (hi - lo) / 2
			l := ps.links[mid]
			if l.row_num < row_num || (l.row_num == row_num && l.col < phys_col) {
				lo = mid + 1
			} else {
				hi = mid
			}
		}
		if lo < len(ps.links) && ps.links[lo].row_num == row_num && ps.links[lo].col == phys_col {
			l := ps.links[lo]
			if l.text_n > 0 {
				txt := wb_str(wb, l.text_lo, l.text_n)
				llo := slab_write_bytes(slab, slab_pos, transmute([]u8)txt)
				append(facts, tape.Fact{lo = llo, node = cell_node, n = l.text_n, kind = .Link}) or_return
				present^ += {.Link}
			}
		}
	}
	return nil
}

@(private, require_results)
finalize_facts_slice :: proc(facts_dyn: []tape.Fact, allocator: runtime.Allocator) -> (out: []tape.Fact, err: runtime.Allocator_Error) {
	if len(facts_dyn) == 0 {
		return nil, nil
	}
	raw := tape.alloc_exact(len(facts_dyn) * size_of(tape.Fact), align_of(tape.Fact), allocator) or_return
	out = ([^]tape.Fact)(raw_data(raw))[:len(facts_dyn)]
	copy(out, facts_dyn)
	return out, nil
}

@(private = "file")
Sheet_Map_Tmp :: struct {
	sm:        tape.Sheet_Map,
	meta:      []u32,
	allocator: runtime.Allocator,
}

@(private = "file")
sheet_map_tmp_destroy :: proc(tmp: ^Sheet_Map_Tmp) {
	if len(tmp.meta) > 0 {
		delete(tmp.meta, tmp.allocator)
	}
	tmp^ = {}
}

// Populates a temporary `Sheet_Map` (borrowing `orig_src` zero-copy) ready to be inlined into a
// single `Doc_Ext` allocation by `tape.make_tabular_ext` or `tape.ext_make`.
@(private = "file", require_results)
build_sheet_map_tmp :: proc(
	wb: ^Parsed_Workbook,
	sopts: Sheet_Options,
	orig_src: []u8,
	tmp: ^Sheet_Map_Tmp,
	allocator: runtime.Allocator,
) -> (err: runtime.Allocator_Error) {
	tmp^ = {allocator = allocator}
	entries := make([dynamic]tape.Sheet_Map_Entry, 0, len(wb.sheets), allocator)
	defer delete(entries)
	row_nums := make([dynamic]u32, allocator)
	defer delete(row_nums)
	col_map := make([dynamic]u32, allocator)
	defer delete(col_map)
	formulas := make([dynamic]tape.Sheet_Formula, allocator)
	defer delete(formulas)
	merges := make([dynamic]tape.Sheet_Merge, allocator)
	defer delete(merges)
	headers := make([dynamic]tape.Sheet_Header, allocator)
	defer delete(headers)
	str_bytes := make([dynamic]u8, allocator)
	defer delete(str_bytes)

	append_sm_str :: proc(buf: ^[dynamic]u8, s: string) -> (lo, n: u32, aerr: runtime.Allocator_Error) {
		lo = u32(len(buf))
		n = u32(len(s))
		if len(s) > 0 {
			append(buf, ..transmute([]u8)s) or_return
		}
		return lo, n, nil
	}

	sel_lo, sel_n := append_sm_str(&str_bytes, sopts.sheet) or_return
	hdr_scratch: [64]u8

	for &ps in wb.sheets {
		sort_sheet_facts(&ps)
		name_lo, name_n := append_sm_str(&str_bytes, wb_str(wb, ps.name_lo, ps.name_n)) or_return
		tgt_lo, tgt_n := append_sm_str(&str_bytes, wb_str(wb, ps.target_lo, ps.target_n)) or_return
		tbl_lo, tbl_n := append_sm_str(&str_bytes, wb_str(wb, ps.table_target_lo, ps.table_target_n)) or_return

		r_lo := u32(len(row_nums))
		h_lo := u32(len(headers))
		hdr_row_num := u32(0)
		if sopts.no_header {
			start := sheet_no_header_start(&ps, sopts.header_row)
			for row in ps.rows[start:] {
				append(&row_nums, row.row_num) or_return
			}
		} else {
			hdr_idx, data_start, virtual := sheet_data_rows(&ps, sopts.header_row)
			if !virtual && hdr_idx < len(ps.rows) {
				hdr_row_num = ps.rows[hdr_idx].row_num
			} else {
				hdr_row_num = u32(sopts.header_row)
			}
			ncols := sheet_effective_width(&ps, hdr_idx)
			if virtual {
				for ci in 0 ..< ncols {
					hname := sheet_virtual_header_text(wb, &ps, ci, hdr_scratch[:])
					hlo, hn := append_sm_str(&str_bytes, hname) or_return
					append(&headers, tape.Sheet_Header{lo = hlo, n = hn}) or_return
				}
			} else if hdr_idx < len(ps.rows) {
				row0 := ps.rows[hdr_idx]
				r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
				for ci in 0 ..< ncols {
					hc := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
					hname := cell_header_text(wb, hc, ci, hdr_scratch[:])
					hlo, hn := append_sm_str(&str_bytes, hname) or_return
					append(&headers, tape.Sheet_Header{lo = hlo, n = hn}) or_return
				}
			}
			if data_start < len(ps.rows) {
				for row in ps.rows[data_start:] {
					append(&row_nums, row.row_num) or_return
				}
			}
		}
		r_n := u32(len(row_nums)) - r_lo
		h_n := u32(len(headers)) - h_lo

		c_lo := u32(len(col_map))
		if len(ps.col_map) > 0 {
			append(&col_map, ..ps.col_map[:]) or_return
		}
		c_n := u32(len(col_map)) - c_lo

		f_lo := u32(len(formulas))
		for pf in ps.formulas {
			ff: tape.Sheet_Formula_Flags
			if pf.is_shared_master { ff += {.Shared_Master} }
			if pf.is_shared_slave  { ff += {.Shared_Slave} }
			if pf.is_array_master  { ff += {.Array_Master} }
			if pf.is_array_slave   { ff += {.Array_Slave} }
			append(&formulas, tape.Sheet_Formula{row_num = pf.row_num, col = pf.col, flags = ff}) or_return
		}
		f_n := u32(len(formulas)) - f_lo

		m_lo := u32(len(merges))
		for pm in ps.merges {
			append(&merges, tape.Sheet_Merge{row_lo = pm.row_lo, row_hi = pm.row_hi, col_lo = pm.col_lo, col_hi = pm.col_hi}) or_return
		}
		m_n := u32(len(merges)) - m_lo

		append(&entries, tape.Sheet_Map_Entry{
			name_lo           = name_lo,
			name_n            = name_n,
			target_lo         = tgt_lo,
			target_n          = tgt_n,
			table_target_lo   = tbl_lo,
			table_target_n    = tbl_n,
			row_lo            = r_lo,
			row_n             = r_n,
			col_lo            = c_lo,
			col_n             = c_n,
			formula_lo        = f_lo,
			formula_n         = f_n,
			merge_lo          = m_lo,
			merge_n           = m_n,
			header_lo         = h_lo,
			header_n          = h_n,
			header_row_num    = hdr_row_num,
			col_offset        = ps.col_offset,
			col_limit         = ps.col_limit,
			row_lo_bound      = ps.row_lo_bound,
			row_hi_bound      = ps.row_hi_bound,
			table_totals_rows = u16(min(ps.table_totals_row_count, int(max(u16)))),
		}) or_return
	}

	sm_flags: tape.Sheet_Map_Flags
	if sopts.all_sheets                      { sm_flags += {.All_Sheets} }
	if sopts.no_header                       { sm_flags += {.No_Header} }
	if wb.date_1904                          { sm_flags += {.Date_1904} }
	if .Skip_Hidden_Sheets in sopts.flags    { sm_flags += {.Skip_Hidden_Sheets} }
	if .Skip_Hidden_Rows in sopts.flags      { sm_flags += {.Skip_Hidden_Rows} }
	if .Skip_Hidden_Cols in sopts.flags      { sm_flags += {.Skip_Hidden_Cols} }

	view := tape.Sheet_Map_View{
		sheets      = entries[:],
		row_nums    = row_nums[:],
		col_map     = col_map[:],
		formulas    = formulas[:],
		merges      = merges[:],
		headers     = headers[:],
		bytes       = str_bytes[:],
		selector_lo = sel_lo,
		selector_n  = sel_n,
		selector    = sopts.selector,
		header_row  = sopts.header_row,
		flags       = sm_flags,
	}
	tmp.meta = tape.sheet_map_pack(view, allocator) or_return
	tmp.sm = tape.Sheet_Map{
		archive = orig_src,
		meta    = tmp.meta,
	}
	return nil
}

@(private = "file", require_results)
make_sheet_ext :: proc(
	wb: ^Parsed_Workbook,
	sopts: Sheet_Options,
	orig_src: []u8,
	allocator: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	if len(orig_src) == 0 {
		return nil, nil
	}
	tmp: Sheet_Map_Tmp
	build_sheet_map_tmp(wb, sopts, orig_src, &tmp, allocator) or_return
	defer sheet_map_tmp_destroy(&tmp)
	return tape.ext_make(tape.Doc_Ext{sheet = tmp.sm}, allocator)
}

@(private, require_results)
build_from_workbook :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	orig_src: []u8,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	total_nodes, total_slab := validate_workbook_constraints(wb, opts, allocator) or_return

	if !sopts.all_sheets && !sopts.no_header {
		return build_single_headed_table(wb, f, opts, orig_src, total_slab, allocator)
	}
	return build_general_workbook(wb, f, opts, orig_src, total_nodes, total_slab, allocator)
}

@(private = "file", require_results)
build_single_headed_table :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	orig_src: []u8,
	total_slab: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	wb_flags, wb_present := workbook_doc_flags(wb)
	hdr_idx, data_start, virtual := 0, 1, false
	if len(wb.sheets) > 0 {
		hdr_idx, data_start, virtual = sheet_data_rows(&wb.sheets[0], sopts.header_row)
	}
	if len(wb.sheets) == 0 || data_start >= len(wb.sheets[0].rows) {
		nodes_raw, nerr := tape.alloc_exact(size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:1]
		nodes[0] = {n = 1, kind = .Array, role = .Value, spelling = 0}
		exact_src, serr := tape.alloc_exact(1, 8, allocator)
		if serr != nil {
			free(raw_data(nodes), allocator)
			return {}, serr
		}
		ext, eerr := make_sheet_ext(wb, sopts, orig_src, allocator)
		if eerr != nil {
			free(raw_data(nodes), allocator)
			free(raw_data(exact_src), allocator)
			return {}, eerr
		}
		return {
			src       = exact_src[:0],
			nodes     = nodes,
			ext       = ext,
			format    = f,
			flags     = tape.Doc_Flags{.Owns_Src} + wb_flags,
			present   = wb_present,
			allocator = allocator,
		}, nil
	}

	ps := &wb.sheets[0]
	sort_sheet_facts(ps)
	ncols := sheet_effective_width(ps, hdr_idx)
	nrows := len(ps.rows) - data_start
	total_nodes := 1 + nrows * (1 + ncols)

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	counts, cerr := tape.alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	owned_src := exact_src[:int(total_slab)]
	defer if err != nil { free(raw_data(owned_src), allocator) }

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	facts_dyn := make([dynamic]tape.Fact, allocator)
	defer delete(facts_dyn)
	has_facts := len(ps.formulas) > 0 || len(ps.comments) > 0 || len(ps.merges) > 0 || len(ps.links) > 0

	slab_pos := u64(0)
	hdr_scratch: [64]u8
	if virtual {
		for ci in 0 ..< ncols {
			hname := sheet_virtual_header_text(wb, ps, ci, hdr_scratch[:])
			lo := slab_write_bytes(owned_src, &slab_pos, transmute([]u8)hname)
			key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		}
	} else {
		row0 := ps.rows[hdr_idx]
		r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
		for ci in 0 ..< ncols {
			c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
			hname := cell_header_text(wb, c, ci, hdr_scratch[:])
			lo := slab_write_bytes(owned_src, &slab_pos, transmute([]u8)hname)
			key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		}
	}

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	stride := 1 + ncols
	#no_bounds_check for r in 0 ..< nrows {
		row_base := 1 + r * stride
		nodes[row_base] = {n = u32(stride), kind = .Object, role = .Value, spelling = row_sp}
		prow := ps.rows[data_start + r]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		rn := len(rcells)
		for ci in 0 ..< ncols {
			cell := rcells[ci] if ci < rn else Cell{kind = .Empty}
			cell_idx := row_base + 1 + ci
			nodes[cell_idx] = cell_to_node_slab(wb, cell, owned_src, &slab_pos)
			if has_facts {
				append_cell_facts(wb, ps, prow.row_num, sheet_phys_col(ps, ci), tape.Node_Index(cell_idx), owned_src, &slab_pos, &facts_dyn, &wb_present) or_return
			}
		}
	}

	final_src := exact_src[:int(slab_pos)]
	sm_tmp: Sheet_Map_Tmp
	sm_ptr: ^tape.Sheet_Map
	if len(orig_src) > 0 {
		build_sheet_map_tmp(wb, sopts, orig_src, &sm_tmp, allocator) or_return
		sm_ptr = &sm_tmp.sm
	}
	defer sheet_map_tmp_destroy(&sm_tmp)

	ext, eerr := tape.make_tabular_ext(final_src, key_nodes, opts.dups, nrows, allocator, sm_ptr, seed = opts.seed)
	if eerr != nil { return {}, eerr }
	defer if err != nil { free(ext, allocator) }

	facts_slice := finalize_facts_slice(facts_dyn[:], allocator) or_return

	return {
		src        = final_src,
		nodes      = nodes,
		facts      = facts_slice,
		counts     = counts,
		ext        = ext,
		format     = f,
		flags      = tape.Doc_Flags{.Owns_Src} + wb_flags,
		present    = wb_present,
		root_close = slab_pos,
		allocator  = allocator,
	}, nil
}

@(private = "file", require_results)
build_general_workbook :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	orig_src: []u8,
	total_nodes: u64,
	total_slab: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	sopts := sheet_opts_of(opts)

	nodes_raw, nerr := tape.alloc_exact(int(total_nodes) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:int(total_nodes)]
	defer if err != nil { free(raw_data(nodes), allocator) }

	exact_src, serr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	owned_src := exact_src[:int(total_slab)]
	defer if err != nil { free(raw_data(owned_src), allocator) }

	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)
	facts_dyn := make([dynamic]tape.Fact, allocator)
	defer delete(facts_dyn)
	wb_flags, wb_present := workbook_doc_flags(wb)

	node_pos := 0
	slab_pos := u64(0)

	if sopts.all_sheets {
		n_sheets := len(wb.sheets)
		nodes[0] = {kind = .Object, role = .Value, spelling = u16(min(n_sheets, int(tape.MAX_CHILDREN)))}
		node_pos = 1
		if n_sheets >= int(tape.MAX_CHILDREN) {
			append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(n_sheets)}) or_return
		}
		for &ps in wb.sheets {
			sort_sheet_facts(&ps)
			sname := wb_str(wb, ps.name_lo, ps.name_n)
			slo := slab_write_bytes(owned_src, &slab_pos, transmute([]u8)sname)
			nodes[node_pos] = {lo = slo, n = u32(len(sname)), kind = .String, role = .Key, spelling = string_spelling(wb, sname)}
			node_pos += 1
			emit_sheet_array(wb, &ps, sopts.no_header, sopts.header_row, nodes, &node_pos, &counts_dyn, &facts_dyn, &wb_present, owned_src, &slab_pos, allocator) or_return
		}
		nodes[0].n = u32(node_pos)
	} else if len(wb.sheets) == 0 {
		nodes[0] = {n = 1, kind = .Array, role = .Value, spelling = 0}
	} else {
		sort_sheet_facts(&wb.sheets[0])
		emit_sheet_array(wb, &wb.sheets[0], true, sopts.header_row, nodes, &node_pos, &counts_dyn, &facts_dyn, &wb_present, owned_src, &slab_pos, allocator) or_return
	}

	counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(counts, counts_dyn[:])
	}
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	facts_slice := finalize_facts_slice(facts_dyn[:], allocator) or_return
	defer if err != nil && raw_data(facts_slice) != nil { free(raw_data(facts_slice), allocator) }

	ext, eerr := make_sheet_ext(wb, sopts, orig_src, allocator)
	if eerr != nil { return {}, eerr }

	return {
		src        = exact_src[:int(slab_pos)],
		nodes      = nodes,
		facts      = facts_slice,
		counts     = counts,
		ext        = ext,
		format     = f,
		flags      = tape.Doc_Flags{.Owns_Src} + wb_flags,
		present    = wb_present,
		root_close = slab_pos,
		allocator  = allocator,
	}, nil
}

@(private = "file", require_results)
emit_sheet_array :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	no_header: bool,
	header_row: u16,
	nodes: []tape.Node,
	node_pos: ^int,
	counts: ^[dynamic]tape.Child_Count,
	facts: ^[dynamic]tape.Fact,
	present: ^tape.Facts,
	slab: []u8,
	slab_pos: ^u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	arr_idx := node_pos^
	has_facts := len(ps.formulas) > 0 || len(ps.comments) > 0 || len(ps.merges) > 0 || len(ps.links) > 0
	if no_header {
		start := sheet_no_header_start(ps, header_row)
		nrows := len(ps.rows) - start
		nodes[arr_idx] = {kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}
		node_pos^ += 1
		if nrows >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
		}
		for prow in ps.rows[start:] {
			row_idx := node_pos^
			cn := int(prow.cell_n)
			nodes[row_idx] = {kind = .Array, role = .Value, spelling = u16(min(cn, int(tape.MAX_CHILDREN)))}
			node_pos^ += 1
			if cn >= int(tape.MAX_CHILDREN) {
				append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(cn)}) or_return
			}
			rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
			for cell, ci in rcells {
				cell_idx := node_pos^
				nodes[cell_idx] = cell_to_node_slab(wb, cell, slab, slab_pos)
				node_pos^ += 1
				if has_facts {
					append_cell_facts(wb, ps, prow.row_num, sheet_phys_col(ps, ci), tape.Node_Index(cell_idx), slab, slab_pos, facts, present) or_return
				}
			}
			nodes[row_idx].n = u32(node_pos^ - row_idx)
		}
		nodes[arr_idx].n = u32(node_pos^ - arr_idx)
		return nil
	}

	hdr_idx, data_start, virtual := sheet_data_rows(ps, header_row)
	if data_start >= len(ps.rows) {
		nodes[arr_idx] = {n = 1, kind = .Array, role = .Value, spelling = 0}
		node_pos^ += 1
		return nil
	}

	ncols := sheet_effective_width(ps, hdr_idx)
	nrows := len(ps.rows) - data_start
	nodes[arr_idx] = {kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}
	node_pos^ += 1
	if nrows >= int(tape.MAX_CHILDREN) {
		append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return knerr }
	defer delete(key_nodes, allocator)
	hdr_scratch: [64]u8
	if virtual {
		for ci in 0 ..< ncols {
			hname := sheet_virtual_header_text(wb, ps, ci, hdr_scratch[:])
			lo := slab_write_bytes(slab, slab_pos, transmute([]u8)hname)
			key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		}
	} else {
		row0 := ps.rows[hdr_idx]
		r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
		for ci in 0 ..< ncols {
			c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
			hname := cell_header_text(wb, c, ci, hdr_scratch[:])
			lo := slab_write_bytes(slab, slab_pos, transmute([]u8)hname)
			key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		}
	}

	for r in 0 ..< nrows {
		row_idx := node_pos^
		nodes[row_idx] = {kind = .Object, role = .Value, spelling = u16(min(ncols, int(tape.MAX_CHILDREN)))}
		node_pos^ += 1
		if ncols >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(ncols)}) or_return
		}
		prow := ps.rows[data_start + r]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		for ci in 0 ..< ncols {
			nodes[node_pos^] = key_nodes[ci]
			cell := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
			cell_idx := node_pos^ + 1
			nodes[cell_idx] = cell_to_node_slab(wb, cell, slab, slab_pos)
			node_pos^ += 2
			if has_facts {
				append_cell_facts(wb, ps, prow.row_num, sheet_phys_col(ps, ci), tape.Node_Index(cell_idx), slab, slab_pos, facts, present) or_return
			}
		}
		nodes[row_idx].n = u32(node_pos^ - row_idx)
	}
	nodes[arr_idx].n = u32(node_pos^ - arr_idx)
	return nil
}
