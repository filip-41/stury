package sheet

import "base:runtime"
import "core:unicode/utf8"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Top-level readers for XLSX and ODS (`detect`, `validate`, `build`, `scan`, `find`)
// and workbook constraint validation + footprint estimation.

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

@(private)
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

@(private = "file")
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

	// Enforce duplicate-key refusal identically in `validate` and `build`.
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
				check_sheet_dup_headers(wb, &ps, &steps, step_limit, allocator) or_return
			}
		}
	}

	// Verify node-count and slab memory budgets match `build` identically.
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
	_, _, err := validate_workbook_constraints(&wb, opts, allocator)
	return err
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
