package sheet

import "base:runtime"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Streaming row reader (`Records`) over XLSX and ODS workbooks.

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
	if _, _, verr := validate_workbook_constraints(&r.wb, r.opts, allocator); verr != nil {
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

	filled := 0
	ps := &r.wb.sheets[0]
	for filled < cap_n && r.row_idx < r.total_rows {
		doc, berr := build_single_row_doc(&r.wb, ps, r.row_idx, sopts.no_header, f, balloc)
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
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if no_header {
		prow := ps.rows[row_idx]
		cn := int(prow.cell_n)
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		slab_bytes := u64(0)
		for cell in rcells {
			slab_bytes += cell_slab_bytes(cell)
		}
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
		slab_raw, serr := tape.alloc_exact(max(int(slab_bytes), 1), 8, balloc)
		if serr != nil { return {}, serr }
		slab := slab_raw[:int(slab_bytes)]
		slab_pos := u64(0)
		for ci in 0 ..< cn {
			nodes[1 + ci] = cell_to_node_slab(wb, rcells[ci], slab, &slab_pos)
		}
		flags := tape.Doc_Flags{}
		if wb.tolerated { flags += {.Tolerated} }
		return {
			src        = slab,
			nodes      = nodes,
			counts     = counts,
			format     = f,
			flags      = flags,
			root_close = slab_pos,
			allocator  = balloc,
		}, nil
	}

	// Headered row -> `.Object` with `ncols` key-value pairs.
	ncols := ps.max_cols
	prow := ps.rows[row_idx + 1]
	rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
	slab_bytes := sheet_header_slab_bytes(wb, ps)
	limit := min(len(rcells), ncols)
	for ci in 0 ..< limit {
		slab_bytes += cell_slab_bytes(rcells[ci])
	}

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
	slab_raw, serr := tape.alloc_exact(max(int(slab_bytes), 1), 8, balloc)
	if serr != nil { return {}, serr }
	slab := slab_raw[:int(slab_bytes)]
	slab_pos := u64(0)

	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< ncols {
		hc := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, hc, ci, hdr_scratch[:])
		klo := slab_write_bytes(slab, &slab_pos, transmute([]u8)hname)
		nodes[1 + 2 * ci] = {lo = klo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
		vc := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
		nodes[1 + 2 * ci + 1] = cell_to_node_slab(wb, vc, slab, &slab_pos)
	}
	flags := tape.Doc_Flags{}
	if wb.tolerated { flags += {.Tolerated} }
	return {
		src        = slab,
		nodes      = nodes,
		counts     = counts,
		format     = f,
		flags      = flags,
		root_close = slab_pos,
		allocator  = balloc,
	}, nil
}
