package arrow

import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow IPC top-level `validate` and serial `build` (`tape.Document`).

// Validates an Arrow IPC File or Stream without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return e
	}
	if !tape.validate_dups(f, opts) {
		return tape.Bad_Option{"dups"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	max_depth := tape.read_depth(opts)
	info := parse_metadata(src, spec, allocator, max_depth, opts.budget) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	check_fields_utf8(info.schema.fields, lax_utf8, nil) or_return

	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return fault_at(dup_at, .Duplicate_Column)
		}
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	steps := u64(0)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for &rb in info.batches {
		for &fld, ci in info.schema.fields {
			co := col_offs[ci]
			ni := co.node_lo
			bi := co.buf_lo
			validate_field_data(src, &rb, &fld, &ni, &bi, lax_utf8, opts.budget, &steps, 2, &scratch, allocator, &zdec, opts.dups) or_return
		}
	}
	return nil
}

// Builds a `tape.Document` from an Arrow IPC File or Stream (serial or parallel RecordBatches).
@(require_results)
build :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}
	max_depth := tape.read_depth(opts)
	info := parse_metadata(src, spec, allocator, max_depth, opts.budget) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	tolerated := false
	check_fields_utf8(info.schema.fields, lax_utf8, &tolerated) or_return

	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	// Parallel RecordBatch decoding for flat tables with >= 2 batches when a `tape.Runner` is supplied.
	if !info.schema.has_nested && opts.runner != nil && opts.runner.threads > 0 && len(info.batches) >= 2 && opts.budget.steps == 0 {
		return build_flat_parallel(src, f, &info, col_offs, opts, tolerated, allocator)
	}

	steps := u64(0)
	backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, nil, 0, len(info.batches), opts.budget, allocator, nil, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps) or_return
	defer {
		for bd in bdata {
			delete(bd.bufs, allocator)
		}
		delete(bdata, allocator)
		delete(name_spans, allocator)
		if err != nil && owns_src && raw_data(backing) != nil {
			free(raw_data(backing), allocator)
		}
	}

	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1

	// Flat scalar table fast path: build compact `Tabular_Ext` (no per-row `.Key` nodes, single allocation).
	if !info.schema.has_nested {
		ncols := len(info.schema.fields)
		if info.num_rows > i64(max(int)) || info.num_rows > max(i64) / i64(1 + ncols) - 1 {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		nrows := int(info.num_rows)
		total_nodes_u64 := 1 + u64(nrows) * u64(1 + ncols)
		if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		total_nodes := int(total_nodes_u64)
		need_counts := (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
		alloc_bytes := total_nodes_u64 * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count)
		if alloc_bytes > effective_decomp_limit(opts.budget) {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
		if nerr != nil {
			return {}, nerr
		}
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
		defer if err != nil {
			free(raw_data(nodes), allocator)
		}

		root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
		nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

		counts: []tape.Child_Count
		if need_counts > 0 {
			craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
			if cerr != nil {
				return {}, cerr
			}
			counts = ([^]tape.Child_Count)(raw_data(craw))[:need_counts]
			ci_w := 0
			if nrows >= int(tape.MAX_CHILDREN) {
				counts[ci_w] = {node = tape.ROOT, count = u32(nrows)}
				ci_w += 1
			}
			if ncols >= int(tape.MAX_CHILDREN) {
				for ri in 0 ..< nrows {
					counts[ci_w] = {node = tape.Node_Index(1 + ri * (1 + ncols)), count = u32(ncols)}
					ci_w += 1
				}
			}
		}
		defer if err != nil && raw_data(counts) != nil {
			free(raw_data(counts), allocator)
		}

		row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		row_stride := 1 + ncols
		w := 1
		#no_bounds_check for &bd in bdata {
			blen := int(bd.length)
			if opts.budget.steps > 0 {
				if u64(blen) > opts.budget.steps - steps {
					return {}, tape.Exceeded{at = 0, kind = .Steps}
				}
				steps += u64(blen)
			}
			for r_base := 0; r_base < blen; r_base += FLAT_CHUNK_ROWS {
				r_end := min(r_base + FLAT_CHUNK_ROWS, blen)
				chunk_n := r_end - r_base
				p := raw_data(nodes)[w:]
				for _ in 0 ..< chunk_n {
					p[0] = {n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
					p = p[row_stride:]
				}
				for &fld, ci in info.schema.fields {
					tol, serr := fill_flat_column(backing, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r_base, r_end, raw_data(nodes)[w + 1 + ci:], row_stride, lax_utf8)
					if serr != nil {
						return {}, serr
					}
					tolerated ||= tol
				}
				w += chunk_n * row_stride
			}
		}

		ext, eerr := make_tabular_ext(backing, &info.schema, col_offs, name_spans, opts.dups, nrows, allocator, opts.seed)
		if eerr != nil {
			return {}, eerr
		}
		flags: tape.Doc_Flags
		present: tape.Facts
		if owns_src { flags += {.Owns_Src} }
		if tolerated { flags += {.Tolerated} }
		if schema_fields_have_dates(info.schema.fields) {
			flags += {.Dates}
			present += {.Tag}
		}
		doc = {
			src        = backing,
			nodes      = nodes,
			format     = f,
			ext        = ext,
			flags      = flags,
			present    = present,
			counts     = counts,
			root_close = u64(len(backing)) if owns_src else u64(len(src)),
			allocator  = allocator,
		}
		return doc, nil
	}

	// Nested table path (`List` / `Large_List` / `Fixed_Size_List` / `Struct` / `Map`):
	// standard `.Object` + `.Key` nodes (since `Tabular_Ext` only supports flat 1-node cells).
	ncols := len(info.schema.fields)
	if info.num_rows > i64(max(int)) || u64(info.num_rows) > max_nodes {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows := int(info.num_rows)
	per_row := u64(1) + 2 * u64(ncols)
	est_cap := u64(1 << 20)
	if opts.budget.memory > 0 {
		est_cap = min(est_cap, max(opts.budget.memory / size_of(tape.Node), u64(16)))
	}
	est_u64 := min(max_nodes, est_cap)
	if per_row > 0 && u64(nrows) <= (est_u64 - 1) / per_row {
		est_u64 = 1 + u64(nrows) * per_row
	}
	nodes_dyn, derr := make([dynamic]tape.Node, 0, int(est_u64), allocator)
	if derr != nil {
		return {}, derr
	}
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	push_node(&nodes_dyn, tape.Node{kind = .Array, role = .Value, spelling = root_sp}) or_return
	if nrows >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(nrows)}); aerr != nil { return {}, aerr }
	}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	for &bd in bdata {
		for r in 0 ..< int(bd.length) {
			row_idx := len(nodes_dyn)
			if u64(row_idx) >= max_nodes {
				return {}, tape.Exceeded{at = 0, kind = .Nodes}
			}
			push_node(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = row_sp}) or_return
			if ncols >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.Node_Index(row_idx), count = u32(ncols)}); aerr != nil { return {}, aerr }
			}
			for &fld, ci in info.schema.fields {
				if u64(len(nodes_dyn)) >= max_nodes {
					return {}, tape.Exceeded{at = 0, kind = .Nodes}
				}
				klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
				push_node(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}) or_return
				emit_value_nodes(&nodes_dyn, &counts_dyn, backing, name_spans, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, opts.budget.steps) or_return
			}
			nodes_dyn[row_idx].n = u32(len(nodes_dyn) - row_idx)
		}
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	if opts.budget.memory > 0 && u64(len(nodes_dyn)) * size_of(tape.Node) + u64(len(counts_dyn)) * size_of(tape.Child_Count) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn[:])

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			free(raw_data(out_nodes), allocator)
			return {}, cerr
		}
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn[:])
	}

	flags: tape.Doc_Flags
	present: tape.Facts
	if owns_src { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	if schema_fields_have_dates(info.schema.fields) {
		flags += {.Dates}
		present += {.Tag}
	}
	doc = {
		src        = backing,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		present    = present,
		counts     = out_counts,
		root_close = u64(len(backing)) if owns_src else u64(len(src)),
		allocator  = allocator,
	}
	if derr := build.builder_dups(&doc, opts.dups, nil, opts.seed); derr != nil {
		// `builder_dups` destroys `doc` on error (including `backing` when `.Owns_Src`), so clear `owns_src`.
		owns_src = false
		return {}, derr
	}
	return doc, nil
}
