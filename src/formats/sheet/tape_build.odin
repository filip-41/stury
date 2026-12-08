package sheet

import "base:intrinsics"
import "base:runtime"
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
		return {lo = lo, n = u32(len(s)), kind = .String, role = .Value, spelling = string_spelling(wb, s)}
	}
	return {kind = .Null, role = .Value}
}

@(private = "file", require_results)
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
	total_nodes, total_slab := validate_workbook_constraints(wb, opts, allocator) or_return

	if !sopts.all_sheets && !sopts.no_header {
		return build_single_headed_table(wb, f, opts, total_slab, allocator)
	}
	return build_general_workbook(wb, f, opts, total_nodes, total_slab, allocator)
}

@(private = "file", require_results)
build_single_headed_table :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
	total_slab: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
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

	exact_src, serr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	owned_src := exact_src[:int(total_slab)]
	defer if err != nil { free(raw_data(owned_src), allocator) }

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	slab_pos := u64(0)
	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< ncols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, c, ci, hdr_scratch[:])
		lo := slab_write_bytes(owned_src, &slab_pos, transmute([]u8)hname)
		key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
	}

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	stride := 1 + ncols
	#no_bounds_check for r in 0 ..< nrows {
		row_base := 1 + r * stride
		nodes[row_base] = {n = u32(stride), kind = .Object, role = .Value, spelling = row_sp}
		prow := ps.rows[r + 1]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		rn := len(rcells)
		for ci in 0 ..< ncols {
			cell := rcells[ci] if ci < rn else Cell{kind = .Empty}
			nodes[row_base + 1 + ci] = cell_to_node_slab(wb, cell, owned_src, &slab_pos)
		}
	}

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
		root_close = slab_pos,
		allocator  = allocator,
	}, nil
}

@(private = "file", require_results)
build_general_workbook :: proc(
	wb: ^Parsed_Workbook,
	f: ^tape.Format,
	opts: Options,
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
			sname := wb_str(wb, ps.name_lo, ps.name_n)
			slo := slab_write_bytes(owned_src, &slab_pos, transmute([]u8)sname)
			nodes[node_pos] = {lo = slo, n = u32(len(sname)), kind = .String, role = .Key, spelling = string_spelling(wb, sname)}
			node_pos += 1
			emit_sheet_array(wb, &ps, sopts.no_header, nodes, &node_pos, &counts_dyn, owned_src, &slab_pos, allocator) or_return
		}
		nodes[0].n = u32(node_pos)
	} else if len(wb.sheets) == 0 {
		nodes[0] = {n = 1, kind = .Array, role = .Value, spelling = 0}
	} else {
		emit_sheet_array(wb, &wb.sheets[0], true, nodes, &node_pos, &counts_dyn, owned_src, &slab_pos, allocator) or_return
	}

	counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(counts, counts_dyn[:])
	}

	flags := tape.Doc_Flags{.Owns_Src}
	if wb.tolerated { flags += {.Tolerated} }
	return {
		src        = owned_src,
		nodes      = nodes,
		counts     = counts,
		format     = f,
		flags      = flags,
		root_close = slab_pos,
		allocator  = allocator,
	}, nil
}

@(private = "file", require_results)
emit_sheet_array :: proc(
	wb: ^Parsed_Workbook,
	ps: ^Parsed_Sheet,
	no_header: bool,
	nodes: []tape.Node,
	node_pos: ^int,
	counts: ^[dynamic]tape.Child_Count,
	slab: []u8,
	slab_pos: ^u64,
	allocator: runtime.Allocator,
) -> tape.Error {
	arr_idx := node_pos^
	if no_header {
		nrows := len(ps.rows)
		nodes[arr_idx] = {kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}
		node_pos^ += 1
		if nrows >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
		}
		for prow in ps.rows {
			row_idx := node_pos^
			cn := int(prow.cell_n)
			nodes[row_idx] = {kind = .Array, role = .Value, spelling = u16(min(cn, int(tape.MAX_CHILDREN)))}
			node_pos^ += 1
			if cn >= int(tape.MAX_CHILDREN) {
				append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(cn)}) or_return
			}
			rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
			for cell in rcells {
				nodes[node_pos^] = cell_to_node_slab(wb, cell, slab, slab_pos)
				node_pos^ += 1
			}
			nodes[row_idx].n = u32(node_pos^ - row_idx)
		}
		nodes[arr_idx].n = u32(node_pos^ - arr_idx)
		return nil
	}

	if len(ps.rows) <= 1 {
		nodes[arr_idx] = {n = 1, kind = .Array, role = .Value, spelling = 0}
		node_pos^ += 1
		return nil
	}

	ncols := ps.max_cols
	nrows := len(ps.rows) - 1
	nodes[arr_idx] = {kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}
	node_pos^ += 1
	if nrows >= int(tape.MAX_CHILDREN) {
		append(counts, tape.Child_Count{node = tape.Node_Index(arr_idx), count = u32(nrows)}) or_return
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return knerr }
	defer delete(key_nodes, allocator)
	hdr_scratch: [64]u8
	row0 := ps.rows[0]
	r0_cells := ps.cells[row0.cell_lo:][:row0.cell_n]
	for ci in 0 ..< ncols {
		c := r0_cells[ci] if ci < len(r0_cells) else Cell{kind = .Empty}
		hname := cell_header_text(wb, c, ci, hdr_scratch[:])
		lo := slab_write_bytes(slab, slab_pos, transmute([]u8)hname)
		key_nodes[ci] = {lo = lo, n = u32(len(hname)), kind = .String, role = .Key, spelling = string_spelling(wb, hname)}
	}

	for r in 0 ..< nrows {
		row_idx := node_pos^
		nodes[row_idx] = {kind = .Object, role = .Value, spelling = u16(min(ncols, int(tape.MAX_CHILDREN)))}
		node_pos^ += 1
		if ncols >= int(tape.MAX_CHILDREN) {
			append(counts, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(ncols)}) or_return
		}
		prow := ps.rows[r + 1]
		rcells := ps.cells[prow.cell_lo:][:prow.cell_n]
		for ci in 0 ..< ncols {
			nodes[node_pos^] = key_nodes[ci]
			cell := rcells[ci] if ci < len(rcells) else Cell{kind = .Empty}
			nodes[node_pos^ + 1] = cell_to_node_slab(wb, cell, slab, slab_pos)
			node_pos^ += 2
		}
		nodes[row_idx].n = u32(node_pos^ - row_idx)
	}
	nodes[arr_idx].n = u32(node_pos^ - arr_idx)
	return nil
}
