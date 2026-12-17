package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow IPC top-level `validate` and serial `build` (`tape.Document`).

// Validates flat table node/memory budgets, allocates the node array, and initializes the root `.Array` node.
@(private, require_results)
alloc_flat_nodes :: proc(
	info: ^File_Info,
	opts: Options,
	allocator: runtime.Allocator,
) -> (nodes: []tape.Node, nrows, need_counts: int, err: tape.Error) {
	return build.alloc_flat_table_nodes(info.num_rows, len(info.schema.fields), opts.budget, tape.effective_decomp_limit(opts.budget), allocator)
}

// Finalizes a flat Arrow `tape.Document` with `Tabular_Ext`, saturated child counts, and date/tolerated flags.
@(private, require_results)
finalize_flat_doc :: proc(
	src, backing: []u8,
	owns_src, tolerated: bool,
	f: ^tape.Format,
	info: ^File_Info,
	col_offs: []Col_Offsets,
	name_spans: []Buf_Span,
	nodes: []tape.Node,
	nrows: int,
	opts: Options,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	counts := tape.alloc_flat_counts(nrows, len(info.schema.fields), allocator) or_return
	defer if err != nil && raw_data(counts) != nil {
		free(raw_data(counts), allocator)
	}
	ext := make_tabular_ext(backing, &info.schema, col_offs, name_spans, opts.dups, nrows, allocator, opts.seed) or_return
	flags: tape.Doc_Flags
	present: tape.Facts
	if owns_src { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	set_doc_date_flags(&flags, &present, info.schema.has_dates)
	return {
		src        = backing,
		nodes      = nodes,
		format     = f,
		ext        = ext,
		flags      = flags,
		present    = present,
		counts     = counts,
		root_close = u64(len(backing)) if owns_src else u64(len(src)),
		allocator  = allocator,
	}, nil
}

// Validates an Arrow IPC File or Stream without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> tape.Error {
	_, info := open_meta(src, spec, opts, allocator, dups_mode = .Validate) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate

	col_offs := compute_col_offsets(&info.schema, allocator) or_return
	defer delete(col_offs, allocator)

	steps := u64(0)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	tmp := make([dynamic]u8, allocator)
	defer delete(tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for &rb in info.batches {
		for &fld, ci in info.schema.fields {
			validate_field_data(src, &rb, &fld, col_offs[ci], lax_utf8, opts.budget, &steps, &scratch, &tmp, allocator, &zdec, opts.dups) or_return
		}
	}
	return nil
}

// Copies dynamic node/count arrays into exact allocations and finalizes a `tape.Document` (clearing `owns_src^` if `builder_dups` frees it).
@(private, require_results)
finish_dyn_doc :: proc(
	backing: []u8,
	owns_src: ^bool,
	root_close: u64,
	tolerated, has_dates: bool,
	f: ^tape.Format,
	nodes_dyn: []tape.Node,
	counts_dyn: []tape.Child_Count,
	dups: tape.Duplicates,
	seed: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn)

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			free(raw_data(out_nodes), allocator)
			return {}, cerr
		}
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn)
	}

	flags: tape.Doc_Flags
	present: tape.Facts
	if owns_src != nil && owns_src^ { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	set_doc_date_flags(&flags, &present, has_dates)
	doc = {
		src        = backing,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		present    = present,
		counts     = out_counts,
		root_close = root_close,
		allocator  = allocator,
	}
	if derr := build.builder_dups(&doc, dups, nil, seed); derr != nil {
		// `builder_dups` destroys `doc` on error (including `backing` when `.Owns_Src`), so clear `owns_src`.
		if owns_src != nil { owns_src^ = false }
		return {}, derr
	}
	return doc, nil
}

// Builds a `tape.Document` from an Arrow IPC File or Stream (serial or parallel RecordBatches).
@(require_results)
build :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	tolerated := false
	f, info := open_meta(src, spec, opts, allocator, tolerated = &tolerated) or_return
	defer destroy_file_info(&info)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	max_depth := tape.read_depth(opts)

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
		nodes, nrows, need_counts := alloc_flat_nodes(&info, opts, allocator) or_return
		defer if err != nil {
			free(raw_data(nodes), allocator)
		}
		if owns_src && opts.budget.memory > 0 {
			total_mem := u64(len(backing)) + u64(len(nodes)) * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count)
			if total_mem > opts.budget.memory {
				return {}, tape.Exceeded{at = 0, kind = .Memory}
			}
		}

		w := 1
		for &bd in bdata {
			tol, next_w, ferr := fill_flat_batch_nodes(backing, info.schema.fields, col_offs, &bd, nodes, w, lax_utf8, &steps, opts.budget.steps)
			if ferr != nil {
				return {}, ferr
			}
			tolerated ||= tol
			w = next_w
		}

		return finalize_flat_doc(src, backing, owns_src, tolerated, f, &info, col_offs, name_spans, nodes, nrows, opts, allocator)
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
	if u64(nrows) <= (est_u64 - 1) / per_row {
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
	fields := info.schema.fields
	max_steps := opts.budget.steps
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
			for &fld, ci in fields {
				if u64(len(nodes_dyn)) >= max_nodes {
					return {}, tape.Exceeded{at = 0, kind = .Nodes}
				}
				co := col_offs[ci]
				klo, kn := field_name_span(&fld, name_spans, co.node_lo)
				push_node(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}) or_return
				emit_value_nodes(&nodes_dyn, &counts_dyn, backing, name_spans, &fld, &bd, co.node_lo, co.buf_lo, r, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, max_steps) or_return
			}
			nodes_dyn[row_idx].n = u32(len(nodes_dyn) - row_idx)
		}
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	if opts.budget.memory > 0 {
		slab_bytes := u64(len(backing)) if owns_src else 0
		if slab_bytes + u64(len(nodes_dyn)) * size_of(tape.Node) + u64(len(counts_dyn)) * size_of(tape.Child_Count) > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}

	return finish_dyn_doc(backing, &owns_src, u64(len(backing)) if owns_src else u64(len(src)), tolerated, info.schema.has_dates, f, nodes_dyn[:], counts_dyn[:], opts.dups, opts.seed, allocator)
}
