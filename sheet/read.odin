package sheet

import "base:intrinsics"
import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Top-level readers for XLSX and ODS: `detect`, `validate`, `build`, `find`, `scan`,
// and streaming `Records` (`records_open`, `records_validate`, `records_find`, `records_scan`).

// Inspects a ZIP payload's entries to distinguish `.xlsx` vs `.ods` without false-positiving arbitrary ZIPs.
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

@(private, require_results)
parse_workbook :: proc(src: []u8, spec: Spec, opts: Options, wb: ^Parsed_Workbook, allocator: runtime.Allocator) -> tape.Error {
	sopts := sheet_opts_of(opts)
	if sopts.all_sheets && sopts.sheet != "" {
		return tape.Bad_Option{"sheet"}
	}
	switch spec {
	case .Xlsx: return xlsx_parse(src, opts, wb, allocator)
	case .Ods:  return ods_parse(src, opts, wb, allocator)
	}
	return tape.Bad_Option{"spec"}
}

@(private = "file")
string_spelling :: proc "contextless" (wb: ^Parsed_Workbook, s: string) -> u16 {
	if wb.tolerated && !utf8.valid_string(s) {
		return tape.SPELLING_DECODE | tape.SPELLING_LAX
	}
	return 0
}

@(private = "file", require_results)
check_sheet_dup_headers :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	steps: ^u64,
	step_limit: u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	if len(ps.rows) == 0 || ps.max_cols <= 1 {
		return nil
	}
	ncols := ps.max_cols
	row0 := ps.rows[0]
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

@(private, require_results)
validate_workbook_constraints :: proc(wb: ^Parsed_Workbook, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	sopts := sheet_opts_of(opts)
	max_depth := tape.read_depth(opts)
	need_depth := u64(3) if sopts.all_sheets else u64(2)
	if need_depth > max_depth {
		return tape.Exceeded{at = 0, kind = .Depth}
	}

	// Enforce duplicate-key refusal identically in `validate` and `build`.
	if opts.dups == .Refuse {
		steps := u64(0)
		step_limit := opts.budget.steps
		if sopts.all_sheets && len(wb.sheets) > 1 {
			seen_sheets, serr := make(map[string]struct{}, len(wb.sheets), allocator)
			if serr != nil { return serr }
			defer delete(seen_sheets)
			for &ps in wb.sheets {
				if step_limit > 0 {
					bump_steps(&steps, step_limit) or_return
				}
				nm := wb_str(wb, ps.name_lo, ps.name_n)
				if nm in seen_sheets {
					return fault_at(0, .Duplicate_Key)
				}
				seen_sheets[nm] = {}
			}
		}
		if !sopts.no_header {
			for &ps in wb.sheets {
				check_sheet_dup_headers(wb, &ps, &steps, step_limit, allocator) or_return
			}
		}
	}

	// Verify node-count and slab memory budgets match `build` identically.
	total_nodes, total_slab := estimate_document_footprint(wb, sopts)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes > max_nodes || total_nodes > u64(max(int)) / size_of(tape.Node) {
		return tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_slab > u64(max(u32)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	mem_cap := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	nodes_bytes := total_nodes * size_of(tape.Node)
	if nodes_bytes > mem_cap || total_slab > mem_cap - nodes_bytes {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	return nil
}

@(private = "file")
cell_slab_bytes :: proc "contextless" (c: Cell) -> u64 {
	switch c.kind {
	case .Empty, .Bool:
		return 0
	case .Int, .Float:
		return 8
	case .String:
		return u64(c.n)
	}
	return 0
}

@(private = "file")
sheet_header_slab_bytes :: proc "contextless" (wb: ^Parsed_Workbook, ps: ^Parsed_Sheet) -> u64 {
	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	total := u64(0)
	for ci in 0 ..< ps.max_cols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		h := cell_header_text(wb, c, ci, hdr_scratch[:])
		total += u64(len(h))
	}
	return total
}

@(private)
estimate_document_footprint :: proc "contextless" (wb: ^Parsed_Workbook, sopts: Sheet_Options) -> (total_nodes: u64, total_slab: u64) {
	if sopts.all_sheets {
		total_nodes = 1
		for &ps in wb.sheets {
			total_nodes += 2 // sheet key + sheet array
			total_slab += u64(ps.name_n)
			if sopts.no_header {
				for r in ps.rows {
					total_nodes += 1 + u64(r.cell_n)
					rcells := ps.cells[r.cell_lo:][:r.cell_n]
					for c in rcells {
						total_slab += cell_slab_bytes(c)
					}
				}
			} else if len(ps.rows) > 1 {
				nrows := u64(len(ps.rows) - 1)
				ncols := u64(ps.max_cols)
				total_nodes += nrows * (1 + 2 * ncols)
				total_slab += sheet_header_slab_bytes(wb, &ps)
				for r in ps.rows[1:] {
					rcells := ps.cells[r.cell_lo:][:r.cell_n]
					limit := min(len(rcells), ps.max_cols)
					for ci in 0 ..< limit {
						total_slab += cell_slab_bytes(rcells[ci])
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
	if sopts.no_header {
		total_nodes = 1
		for r in ps.rows {
			total_nodes += 1 + u64(r.cell_n)
			rcells := ps.cells[r.cell_lo:][:r.cell_n]
			for c in rcells {
				total_slab += cell_slab_bytes(c)
			}
		}
		return total_nodes, total_slab
	}
	if len(ps.rows) <= 1 {
		return 1, 0
	}
	nrows := u64(len(ps.rows) - 1)
	ncols := u64(ps.max_cols)
	total_nodes = 1 + nrows * (1 + ncols)
	total_slab = sheet_header_slab_bytes(wb, ps)
	for r in ps.rows[1:] {
		rcells := ps.cells[r.cell_lo:][:r.cell_n]
		limit := min(len(rcells), ps.max_cols)
		for ci in 0 ..< limit {
			total_slab += cell_slab_bytes(rcells[ci])
		}
	}
	return total_nodes, total_slab
}

// Validates an XLSX or ODS archive with full parity against `build`.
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
	return validate_workbook_constraints(&wb, opts, allocator)
}

// ============================================================================
// Tape Document Materialization (`build`)
// ============================================================================

@(private, require_results)
slab_push_bytes :: proc(slab: ^[dynamic]u8, b: []u8, budget: tape.Budget) -> (lo: u64, err: tape.Error) {
	if len(b) == 0 {
		return u64(len(slab)), nil
	}
	if u64(len(slab)) + u64(len(b)) > u64(max(u32)) {
		return 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	mem_cap := budget.memory if budget.memory > 0 else DEFAULT_MAX_INFLATE
	if u64(len(slab)) + u64(len(b)) > mem_cap {
		return 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	lo = u64(len(slab))
	if _, aerr := append(slab, ..b); aerr != nil {
		return 0, aerr
	}
	return lo, nil
}

@(private, require_results)
cell_to_node :: proc(wb: ^Parsed_Workbook, cell: Cell, slab: ^[dynamic]u8, budget: tape.Budget) -> (node: tape.Node, err: tape.Error) {
	switch cell.kind {
	case .Empty:
		return {kind = .Null, role = .Value}, nil
	case .Bool:
		return {kind = .True if cell.b else .False, role = .Value}, nil
	case .Int:
		raw: [8]u8
		intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(cell.i))
		lo := slab_push_bytes(slab, raw[:], budget) or_return
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_I64}, nil
	case .Float:
		raw: [8]u8
		intrinsics.unaligned_store((^u64le)(&raw[0]), u64le(transmute(u64)cell.f))
		lo := slab_push_bytes(slab, raw[:], budget) or_return
		return {lo = lo, n = 8, kind = .Number, role = .Value, spelling = NUM_F64}, nil
	case .String:
		s := wb_str(wb, cell.lo, cell.n)
		lo := slab_push_bytes(slab, transmute([]u8)s, budget) or_return
		return {lo = lo, n = u32(len(s)), kind = .String, role = .Value, spelling = string_spelling(wb, s)}, nil
	}
	return {kind = .Null, role = .Value}, nil
}

@(private, require_results)
alloc_flat_counts :: proc(nrows, ncols: int, allocator: runtime.Allocator) -> (counts: []tape.Child_Count, err: runtime.Allocator_Error) {
	need := (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
	if need == 0 {
		return nil, nil
	}
	craw := tape.alloc_exact(need * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator) or_return
	counts = ([^]tape.Child_Count)(raw_data(craw))[:need]
	ci := 0
	if nrows >= int(tape.MAX_CHILDREN) {
		counts[ci] = {node = tape.ROOT, count = u32(nrows)}
		ci += 1
	}
	if ncols >= int(tape.MAX_CHILDREN) {
		stride := 1 + ncols
		for r in 0 ..< nrows {
			counts[ci] = {node = tape.Node_Index(1 + r * stride), count = u32(ncols)}
			ci += 1
		}
	}
	return counts, nil
}

@(private, require_results)
build_from_workbook :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	validate_workbook_constraints(wb, opts, allocator) or_return

	if !sopts.all_sheets && !sopts.no_header {
		return build_single_headed_table(wb, f, opts, allocator)
	}
	return build_general_workbook(wb, f, opts, allocator)
}

@(private, require_results)
build_single_headed_table :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	slab := make([dynamic]u8, allocator)
	defer delete(slab)

	if len(wb.sheets) == 0 || len(wb.sheets[0].rows) <= 1 {
		nodes_raw, nerr := tape.alloc_exact(size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:1]
		nodes[0] = {n = 1, kind = .Array, role = .Value, spelling = 0}
		exact_src, serr := tape.alloc_exact(1, 8, allocator)
		if serr != nil {
			free(raw_data(nodes), allocator)
			return {}, serr
		}
		flags := tape.Doc_Flags{.Owns_Src}
		if wb.tolerated { flags += {.Tolerated} }
		return {
			src       = exact_src[:0],
			nodes     = nodes,
			format    = f,
			flags     = flags,
			allocator = allocator,
		}, nil
	}

	ps := &wb.sheets[0]
	ncols := ps.max_cols
	nrows := len(ps.rows) - 1
	total_nodes := 1 + nrows * (1 + ncols)

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	counts, cerr := alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< ncols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, c, ci, hdr_scratch[:])
		lo := slab_push_bytes(&slab, transmute([]u8)hname, opts.budget) or_return
		key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
	}

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	stride := 1 + ncols
	for r in 0 ..< nrows {
		row_base := 1 + r * stride
		nodes[row_base] = {n = u32(stride), kind = .Object, role = .Value, spelling = row_sp}
		prow := ps.rows[r + 1]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		for ci in 0 ..< ncols {
			cell := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
			nodes[row_base + 1 + ci] = cell_to_node(wb, cell, &slab, opts.budget) or_return
		}
	}

	mem_cap := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	nodes_bytes := u64(total_nodes) * size_of(tape.Node)
	if nodes_bytes > mem_cap || u64(len(slab)) > mem_cap - nodes_bytes {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	if len(slab) > 0 { copy(exact_src, slab[:]) }
	owned_src := exact_src[:len(slab)]
	defer if err != nil { free(raw_data(owned_src), allocator) }

	ext, eerr := tape.make_tabular_ext(owned_src, key_nodes, opts.dups, nrows, allocator)
	if eerr != nil { return {}, eerr }

	flags := tape.Doc_Flags{.Owns_Src}
	if wb.tolerated { flags += {.Tolerated} }
	return {
		src        = owned_src,
		nodes      = nodes,
		counts     = counts,
		ext        = ext,
		format     = f,
		flags      = flags,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}, nil
}

@(private, require_results)
build_general_workbook :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	sopts := sheet_opts_of(opts)
	nodes_dyn := make([dynamic]tape.Node, allocator)
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)
	slab := make([dynamic]u8, allocator)
	defer delete(slab)

	if sopts.all_sheets {
		// Root `.Object`: `{ sheet_name: [ ... ], ... }`.
		n_sheets := len(wb.sheets)
		append(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = u16(min(n_sheets, int(tape.MAX_CHILDREN)))}) or_return
		if n_sheets >= int(tape.MAX_CHILDREN) {
			append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(n_sheets)}) or_return
		}
		for &ps in wb.sheets {
			sname := wb_str(wb, ps.name_lo, ps.name_n)
			slo := slab_push_bytes(&slab, transmute([]u8)sname, opts.budget) or_return
			append(&nodes_dyn, tape.Node{lo = slo, n = u32(len(sname)), kind = .String, role = .Key, spelling = string_spelling(wb, sname)}) or_return
			emit_sheet_array(wb, &ps, sopts.no_header, opts.budget, &nodes_dyn, &counts_dyn, &slab, allocator) or_return
		}
		nodes_dyn[0].n = u32(len(nodes_dyn))
	} else {
		// Single sheet, `no_header == true`: root `.Array` of row `.Array`s.
		if len(wb.sheets) == 0 {
			append(&nodes_dyn, tape.Node{n = 1, kind = .Array, role = .Value, spelling = 0}) or_return
		} else {
			emit_sheet_array(wb, &wb.sheets[0], true, opts.budget, &nodes_dyn, &counts_dyn, &slab, allocator) or_return
		}
	}

	mem_cap := opts.budget.memory if opts.budget.memory > 0 else DEFAULT_MAX_INFLATE
	nodes_bytes := u64(len(nodes_dyn)) * size_of(tape.Node)
	if nodes_bytes > mem_cap || u64(len(slab)) > mem_cap - nodes_bytes {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(nodes, nodes_dyn[:])
	defer if err != nil { free(raw_data(nodes), allocator) }

	counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(counts, counts_dyn[:])
	}
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	if len(slab) > 0 { copy(exact_src, slab[:]) }
	owned_src := exact_src[:len(slab)]

	flags := tape.Doc_Flags{.Owns_Src}
	if wb.tolerated { flags += {.Tolerated} }
	return {
		src        = owned_src,
		nodes      = nodes,
		counts     = counts,
		format     = f,
		flags      = flags,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}, nil
}

@(private = "file", require_results)
emit_sheet_array :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	no_header: bool,
	budget: tape.Budget,
	nodes: ^[dynamic]tape.Node,
	counts: ^[dynamic]tape.Child_Count,
	slab: ^[dynamic]u8,
	allocator: runtime.Allocator,
) -> tape.Error {
	arr_idx := len(nodes)
	if no_header {
		nrows := len(ps.rows)
		append(nodes, tape.Node{kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}) or_return
		if nrows >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
		}
		for prow in ps.rows {
			row_idx := len(nodes)
			cn := int(prow.cell_n)
			append(nodes, tape.Node{kind = .Array, role = .Value, spelling = u16(min(cn, int(tape.MAX_CHILDREN)))}) or_return
			if cn >= int(tape.MAX_CHILDREN) {
				append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(cn)}) or_return
			}
			rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
			for cell in rcells {
				nd := cell_to_node(wb, cell, slab, budget) or_return
				append(nodes, nd) or_return
			}
			nodes[row_idx].n = u32(len(nodes) - row_idx)
		}
		nodes[arr_idx].n = u32(len(nodes) - arr_idx)
		return nil
	}

	if len(ps.rows) <= 1 {
		append(nodes, tape.Node{n = 1, kind = .Array, role = .Value, spelling = 0}) or_return
		return nil
	}

	ncols := ps.max_cols
	nrows := len(ps.rows) - 1
	append(nodes, tape.Node{kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}) or_return
	if nrows >= int(tape.MAX_CHILDREN) {
		append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
	}

	// Intern header keys once into `slab`.
	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return knerr }
	defer delete(key_nodes, allocator)
	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< ncols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, c, ci, hdr_scratch[:])
		lo := slab_push_bytes(slab, transmute([]u8)hname, budget) or_return
		key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
	}

	for r in 0 ..< nrows {
		row_idx := len(nodes)
		append(nodes, tape.Node{kind = .Object, role = .Value, spelling = u16(min(ncols, int(tape.MAX_CHILDREN)))}) or_return
		if ncols >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(ncols)}) or_return
		}
		prow := ps.rows[r + 1]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		for ci in 0 ..< ncols {
			append(nodes, key_nodes[ci]) or_return
			cell := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
			nd := cell_to_node(wb, cell, slab, budget) or_return
			append(nodes, nd) or_return
		}
		nodes[row_idx].n = u32(len(nodes) - row_idx)
	}
	nodes[arr_idx].n = u32(len(nodes) - arr_idx)
	return nil
}

// Builds a `tape.Document` from an XLSX or ODS workbook.
@(require_results)
build :: proc(src: []u8, spec := Spec.Xlsx, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	wb: Parsed_Workbook
	workbook_init(&wb, allocator)
	defer workbook_destroy(&wb)

	parse_workbook(src, spec, opts, &wb, allocator) or_return
	return build_from_workbook(&wb, f, opts, allocator)
}

// Demand-driven scan returning a `tape.Document` with `Partial` answers and full Goal 1 validation parity.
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

	doc := build(src, spec, opts, allocator) or_return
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

// ============================================================================
// Streaming Row Reader (`Records`)
// ============================================================================

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	inited:        bool,
	wb:            Parsed_Workbook,
	row_idx:       int,
	total_rows:    int,
}

#assert(offset_of(Records, records) == 0)

@(private = "file")
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	workbook_destroy(&r.wb)
	r.inited = false
}

// Opens a framed record reader over an XLSX or ODS buffer.
records_open :: proc(
	src: []u8,
	framing := tape.Framing.Elements,
	spec := Spec.Xlsx,
	opts := Options{},
	path: []tape.Step = nil,
) -> (r: Records) {
	r.spec = spec
	if ops_build.records_init_common(
		&r.records,
		src,
		framing,
		u8(spec),
		u8(max(Spec)),
		as(spec),
		opts,
		path,
		{.Elements, .Lines, .Concatenated},
		{},
		records_release,
	) && len(path) > 0 {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
	}
	return r
}

@(private = "file")
records_ensure_init :: proc(r: ^Records, allocator: runtime.Allocator) -> bool {
	if r.at == .Done {
		return false
	}
	if r.inited {
		return true
	}
	workbook_init(&r.wb, allocator)
	if perr := parse_workbook(r.src, r.spec, r.opts, &r.wb, allocator); perr != nil {
		workbook_destroy(&r.wb)
		r.err, r.at = perr, .Done
		return false
	}
	if verr := validate_workbook_constraints(&r.wb, r.opts, allocator); verr != nil {
		workbook_destroy(&r.wb)
		r.err, r.at = verr, .Done
		return false
	}
	sopts := sheet_opts_of(r.opts)
	if sopts.all_sheets {
		r.total_rows = 1
	} else if len(r.wb.sheets) == 0 {
		r.total_rows = 0
	} else {
		ps := &r.wb.sheets[0]
		if sopts.no_header {
			r.total_rows = len(ps.rows)
		} else {
			r.total_rows = max(len(ps.rows) - 1, 0)
		}
	}
	r.row_idx = 0
	r.inited = true
	r.at = .Open
	return true
}

records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	_ = out
	if !records_ensure_init(r, allocator) {
		return 0
	}
	r.index = u64(r.total_rows)
	r.row_idx = r.total_rows
	r.at = .Done
	return 0
}

records_find :: proc(
	r: ^Records,
	path: []tape.Step,
	out: []tape.Record,
	answers: []tape.Span_Answer,
	read := tape.Read_Options{},
	allocator := context.allocator,
) -> int {
	_, _, _, _ = path, out, answers, read
	if !records_ensure_init(r, allocator) {
		return 0
	}
	if r.row_idx >= r.total_rows {
		r.at = .Done
		return 0
	}
	r.err = fault_at(0, .Not_Addressable)
	r.at = .Done
	return 0
}

records_scan :: proc(
	r: ^Records,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	read := tape.Read_Options{},
	allocator := context.allocator,
) -> int {
	_ = read
	if !records_ensure_init(r, allocator) {
		return 0
	}
	f := &FORMATS[r.spec]
	if demand != nil && !tape.path_dups(f, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	if r.row_idx >= r.total_rows {
		r.at = .Done
		return 0
	}
	cap_n := min(len(out), len(docs))
	if cap_n == 0 {
		return 0
	}
	balloc := tape.record_block_batch(&r.block, allocator)
	sopts := sheet_opts_of(r.opts)

	filled := 0
	if sopts.all_sheets {
		doc, berr := build_from_workbook(&r.wb, f, r.opts, balloc)
		if berr != nil {
			r.err, r.at = berr, .Done
			return 0
		}
		if demand != nil && len(demand.paths) > 0 {
			qdoc, qerr := ops_build.query(tape.Reader{doc = &doc}, demand, r.opts, balloc)
			if qerr != nil {
				r.err, r.at = qerr, .Done
				return 0
			}
			doc.partial = qdoc.partial
			qdoc.partial = nil
		}
		doc.flags += {.Borrowed}
		doc.flags -= {.Owns_Src}
		out[0] = {lo = 0, hi = u64(len(r.src))}
		docs[0] = doc
		r.index += 1
		r.row_idx = 1
		r.at = .Done
		return 1
	}

	ps := &r.wb.sheets[0]
	for filled < cap_n && r.row_idx < r.total_rows {
		doc, berr := build_single_row_doc(&r.wb, ps, r.row_idx, sopts.no_header, f, r.opts, balloc)
		if berr != nil {
			r.err, r.at = berr, .Done
			break
		}
		if demand != nil && len(demand.paths) > 0 {
			qdoc, qerr := ops_build.query(tape.Reader{doc = &doc}, demand, r.opts, balloc)
			if qerr != nil {
				r.err, r.at = qerr, .Done
				break
			}
			doc.partial = qdoc.partial
			qdoc.partial = nil
		}
		doc.flags += {.Borrowed}
		doc.flags -= {.Owns_Src}
		out[filled] = {lo = 0, hi = u64(len(r.src))}
		docs[filled] = doc
		r.index += 1
		r.row_idx += 1
		filled += 1
	}
	if r.row_idx >= r.total_rows {
		r.at = .Done
	}
	return filled
}

@(private = "file", require_results)
build_single_row_doc :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	row_idx: int,
	no_header: bool,
	f: ^tape.Format,
	opts: Options,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	slab := make([dynamic]u8, balloc)

	if no_header {
		prow := ps.rows[row_idx]
		cn := int(prow.cell_n)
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
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		for ci in 0 ..< cn {
			nodes[1 + ci] = cell_to_node(wb, rcells[ci], &slab, opts.budget) or_return
		}
		flags := tape.Doc_Flags{}
		if wb.tolerated { flags += {.Tolerated} }
		return {
			src        = slab[:],
			nodes      = nodes,
			counts     = counts,
			format     = f,
			flags      = flags,
			root_close = u64(len(slab)),
			allocator  = balloc,
		}, nil
	}

	// Headered row -> `.Object` with `ncols` key-value pairs.
	ncols := ps.max_cols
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
	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	prow := ps.rows[row_idx + 1]
	rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
	for ci in 0 ..< ncols {
		hc := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, hc, ci, hdr_scratch[:])
		klo := slab_push_bytes(&slab, transmute([]u8)hname, opts.budget) or_return
		nodes[1 + 2 * ci] = {lo = klo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		vc := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
		nodes[1 + 2 * ci + 1] = cell_to_node(wb, vc, &slab, opts.budget) or_return
	}
	flags := tape.Doc_Flags{}
	if wb.tolerated { flags += {.Tolerated} }
	return {
		src        = slab[:],
		nodes      = nodes,
		counts     = counts,
		format     = f,
		flags      = flags,
		root_close = u64(len(slab)),
		allocator  = balloc,
	}, nil
}
