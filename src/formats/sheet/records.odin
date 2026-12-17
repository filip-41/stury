package sheet

import "base:runtime"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Streaming row reader (`Records`) over XLSX and ODS workbooks.

Records :: struct {
	using records:      tape.Records,
	spec:               Spec,
	inited:             bool,
	stream_tried:       bool,
	stream:             ^Xlsx_Stream,
	wb:                 Parsed_Workbook,
	row_idx:            int,
	total_rows:         int,
	// Row geometry + workbook flags computed once in `records_ensure_init` (like `total_rows`):
	// rescanning the sheets/rows for every streamed row made the reader O(n^2) in the row count.
	hdr_idx:            int, // header row index in the first sheet (headed mode)
	data_start:         int, // first data row index (headed mode)
	virtual:            bool, // header row absent: column-letter header names
	width:              int, // effective headed-table width in columns
	header_slab_bytes:  u64, // slab bytes the resolved header names occupy per row document
	no_header_start:    int, // first emitted row index (no-header mode)
	wb_flags:           tape.Doc_Flags,
	wb_present:         tape.Facts,
}

#assert(offset_of(Records, records) == 0)

@(private = "file")
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	if r.stream != nil {
		xlsx_stream_destroy(r.stream)
		r.stream = nil
	}
	workbook_destroy(&r.wb)
	r.inited = false
	r.stream_tried = false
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
	if _, _, verr := validate_workbook_constraints(&r.wb, r.opts, allocator); verr != nil {
		workbook_destroy(&r.wb)
		r.err, r.at = verr, .Done
		return false
	}
	sopts := sheet_opts_of(r.opts)
	r.wb_flags, r.wb_present = workbook_doc_flags(&r.wb)
	if sopts.all_sheets {
		r.total_rows = 1
	} else if len(r.wb.sheets) == 0 {
		r.total_rows = 0
	} else {
		ps := &r.wb.sheets[0]
		sort_sheet_facts(ps)
		if sopts.no_header {
			r.no_header_start = sheet_no_header_start(ps, sopts.header_row)
			r.total_rows = max(len(ps.rows) - r.no_header_start, 0)
		} else {
			r.hdr_idx, r.data_start, r.virtual = sheet_data_rows(ps, sopts.header_row)
			r.width = sheet_effective_width(ps, r.hdr_idx) if r.data_start < len(ps.rows) else 0
			r.header_slab_bytes = sheet_header_slab_bytes(&r.wb, ps, r.hdr_idx, r.virtual, r.width) if r.data_start < len(ps.rows) else 0
			r.total_rows = max(len(ps.rows) - r.data_start, 0)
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

@(require_results)
records_next :: proc(
	r: ^Records,
	out: []tape.Record,
	allocator := context.allocator,
) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	f := &FORMATS[r.spec]
	if !tape.validate_dups(f, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	limit := len(out)
	if limit == 0 {
		return 0
	}
	filled := 0
	for filled < limit && r.row_idx < r.total_rows {
		out[filled] = {lo = 0, hi = u64(len(r.src))}
		filled += 1
		r.row_idx += 1
		r.index += 1
	}
	if r.row_idx >= r.total_rows {
		r.at = .Done
	}
	return filled
}

records_scan :: proc(
	r: ^Records,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	read := tape.Read_Options{},
	allocator := context.allocator,
) -> int {
	if r.at == .Done {
		return 0
	}
	f := &FORMATS[r.spec]
	if demand != nil && !tape.path_dups(f, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}

	if !r.inited && !r.stream_tried && r.spec == .Xlsx {
		r.stream_tried = true
		st, opened, serr := xlsx_stream_try_open(r.src, r.opts, allocator)
		if serr != nil {
			r.err, r.at = serr, .Done
			return 0
		}
		if opened {
			r.stream = st
			r.inited = true
			r.at = .Open
		}
	}

	if r.stream != nil {
		cap_n := min(len(out), len(docs))
		if cap_n == 0 {
			return 0
		}
		balloc := tape.record_block_batch(&r.block, allocator)
		filled := 0
		for filled < cap_n {
			doc, ok, berr := xlsx_stream_next_doc(r.stream, f, read.keep_origins, balloc)
			if berr != nil {
				r.err, r.at = berr, .Done
				break
			}
			if !ok {
				r.at = .Done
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
		return filled
	}

	if !records_ensure_init(r, allocator) {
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

	if sopts.all_sheets {
		doc, berr := build_from_workbook(&r.wb, f, r.opts, nil, balloc)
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

	filled := 0
	ps := &r.wb.sheets[0]
	for filled < cap_n && r.row_idx < r.total_rows {
		doc, berr := build_single_row_doc(&r.wb, ps, r, f, read.keep_origins, balloc)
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

@(private, require_results)
make_single_row_sheet_ext_raw :: proc(
	sh_name: string,
	row_num: u32,
	col_map: []u32,
	col_offset: u32,
	col_limit: u32,
	no_header: bool,
	balloc: runtime.Allocator,
) -> (ext: ^tape.Doc_Ext, err: runtime.Allocator_Error) {
	entries := [1]tape.Sheet_Map_Entry{{
		name_lo    = 0,
		name_n     = u32(len(sh_name)),
		row_lo     = 0,
		row_n      = 1,
		col_lo     = 0,
		col_n      = u32(len(col_map)),
		col_offset = col_offset,
		col_limit  = col_limit,
	}}
	rnums := [1]u32{row_num}
	flags: tape.Sheet_Map_Flags = {.Single_Row}
	if no_header { flags += {.No_Header} }
	view := tape.Sheet_Map_View{
		sheets   = entries[:],
		row_nums = rnums[:],
		col_map  = col_map,
		bytes    = transmute([]u8)sh_name,
		flags    = flags,
	}
	meta := tape.sheet_map_pack(view, balloc) or_return
	return tape.ext_make(tape.Doc_Ext{sheet = tape.Sheet_Map{meta = meta}}, balloc)
}

@(private)
Single_Row_Spec :: struct {
	wb:                ^Parsed_Workbook,
	ps:                ^Parsed_Sheet,          // non-nil for parsed-workbook records
	stream:            ^Xlsx_Stream,           // non-nil for streaming XLSX records
	override_formulas: []Stream_Owned_Formula, // non-nil for streaming blank-row override formulas
	rcells:            []Cell,
	hdr_cells:         []Cell,
	sheet_name:        string,
	col_map:           []u32,
	col_offset:        u32,
	col_limit:         u32,
	row_num:           u32,
	ncols:             int,
	cached_hdr_width:  int,
	cached_hdr_bytes:  u64,
	no_header:         bool,
	virtual_headers:   bool,
	has_facts:         bool,
	keep_origins:      bool,
	flags:             tape.Doc_Flags,
	present:           tape.Facts,
}

@(private = "file")
row_spec_header_name :: #force_inline proc "contextless" (spec: ^Single_Row_Spec, ci: int, scratch: []u8) -> string {
	if spec.virtual_headers {
		if spec.ps != nil {
			return sheet_virtual_header_text(spec.wb, spec.ps, ci, scratch)
		}
		return col_index_to_letters(ci, scratch)
	}
	if ci < len(spec.hdr_cells) {
		return cell_header_text(spec.wb, spec.hdr_cells[ci], ci, scratch)
	}
	return col_index_to_letters(ci, scratch)
}

// Unified single-row `tape.Document` builder shared by `records.odin` and `xlsx_stream.odin`.
@(private, require_results)
build_row_document :: proc(
	spec: ^Single_Row_Spec,
	f: ^tape.Format,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ncols := len(spec.rcells) if spec.no_header else spec.ncols
	slab_bytes := u64(0)
	hdr_scratch: [64]u8
	if !spec.no_header {
		slab_bytes = spec.cached_hdr_bytes
		if ncols > spec.cached_hdr_width {
			for ci in spec.cached_hdr_width ..< ncols {
				slab_bytes += u64(len(row_spec_header_name(spec, ci, hdr_scratch[:])))
			}
		}
	}
	limit := min(len(spec.rcells), ncols)
	for ci in 0 ..< limit {
		slab_bytes += cell_slab_bytes(spec.rcells[ci])
	}
	if spec.has_facts {
		if spec.ps != nil {
			for ci in 0 ..< ncols {
				slab_bytes += cell_facts_slab_bytes(spec.ps, spec.row_num, sheet_phys_col(spec.ps, ci))
			}
		} else if spec.stream != nil {
			for ci in 0 ..< ncols {
				if ft, ok := stream_formula_at(spec.stream, spec.row_num, spec.col_offset + u32(ci), spec.override_formulas); ok {
					slab_bytes += u64(len(ft))
				}
			}
		}
	}

	total := (1 + ncols) if spec.no_header else (1 + 2 * ncols)
	nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
	nodes[0] = {
		n        = u32(total),
		kind     = .Array if spec.no_header else .Object,
		role     = .Value,
		spelling = u16(min(ncols, int(tape.MAX_CHILDREN))),
	}
	counts: []tape.Child_Count
	if ncols >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
		counts[0] = {node = tape.ROOT, count = u32(ncols)}
	}
	slab_raw, serr := tape.alloc_exact(max(int(slab_bytes), 1), 8, balloc)
	if serr != nil { return {}, serr }
	slab := slab_raw[:int(slab_bytes)]
	slab_pos := u64(0)
	facts_dyn := make([dynamic]tape.Fact, balloc)
	row_flags := spec.flags
	row_present := spec.present

	for ci in 0 ..< ncols {
		vnode: tape.Node_Index
		if spec.no_header {
			vnode = tape.Node_Index(1 + ci)
		} else {
			hname := row_spec_header_name(spec, ci, hdr_scratch[:])
			klo := slab_write_bytes(slab, &slab_pos, transmute([]u8)hname)
			nodes[1 + 2 * ci] = {lo = klo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(spec.wb, hname)}
			vnode = tape.Node_Index(1 + 2 * ci + 1)
		}
		vc := spec.rcells[ci] if ci < len(spec.rcells) else Cell{kind = .Empty}
		nodes[vnode] = cell_to_node_slab(spec.wb, vc, slab, &slab_pos)
		if spec.has_facts {
			if spec.ps != nil {
				append_cell_facts(spec.wb, spec.ps, spec.row_num, sheet_phys_col(spec.ps, ci), vnode, slab, &slab_pos, &facts_dyn, &row_present) or_return
			} else if spec.stream != nil {
				if ft, ok := stream_formula_at(spec.stream, spec.row_num, spec.col_offset + u32(ci), spec.override_formulas); ok {
					flo := slab_write_bytes(slab, &slab_pos, transmute([]u8)ft)
					append(&facts_dyn, tape.Fact{node = vnode, kind = .Formula, lo = flo, n = u32(len(ft))}) or_return
					row_present += {.Formula}
					row_flags += {.Formulas}
				}
			}
		}
	}

	row_ext: ^tape.Doc_Ext
	if spec.keep_origins {
		row_ext = make_single_row_sheet_ext_raw(
			spec.sheet_name,
			spec.row_num,
			spec.col_map,
			spec.col_offset,
			spec.col_limit,
			spec.no_header,
			balloc,
		) or_return
	}
	return {
		src        = slab[:int(slab_pos)],
		nodes      = nodes,
		facts      = facts_dyn[:],
		counts     = counts,
		format     = f,
		flags      = row_flags,
		present    = row_present,
		root_close = slab_pos,
		ext        = row_ext,
		allocator  = balloc,
	}, nil
}

// Builds one streamed row document from the geometry cached on `r` by `records_ensure_init`:
// no workbook/row rescans happen here, so streaming stays O(rows) overall instead of O(rows^2).
@(private = "file", require_results)
build_single_row_doc :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	r: ^Records,
	f: ^tape.Format,
	keep_origins: bool,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	no_header := sheet_opts_of(r.opts).no_header
	prow := ps.rows[(r.no_header_start if no_header else r.data_start) + r.row_idx]
	hdr_cells: []Cell
	if !no_header && !r.virtual {
		row0 := ps.rows[r.hdr_idx]
		hdr_cells = ps.cells[row0.cell_lo:][:row0.cell_n]
	}
	spec := Single_Row_Spec{
		wb               = wb,
		ps               = ps,
		rcells           = ps.cells[prow.cell_lo:][:prow.cell_n],
		hdr_cells        = hdr_cells,
		sheet_name       = wb_str(wb, ps.name_lo, ps.name_n),
		col_map          = ps.col_map[:],
		col_offset       = ps.col_offset,
		col_limit        = ps.col_limit,
		row_num          = prow.row_num,
		ncols            = r.width,
		cached_hdr_width = r.width,
		cached_hdr_bytes = r.header_slab_bytes,
		no_header        = no_header,
		virtual_headers  = r.virtual,
		has_facts        = len(ps.formulas) > 0 || len(ps.comments) > 0 || len(ps.merges) > 0 || len(ps.links) > 0,
		keep_origins     = keep_origins,
		flags            = r.wb_flags,
		present          = r.wb_present,
	}
	return build_row_document(&spec, f, balloc)
}
