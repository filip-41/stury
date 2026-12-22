package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Arrow IPC top-level `validate` and serial `build` (`tape.Document`).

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
	ncols := len(info.schema.fields)
	keys := tape.alloc_slice(tape.Node, ncols, allocator) or_return
	defer delete(keys, allocator)
	for &fld, ci in info.schema.fields {
		klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
		keys[ci] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}
	}
	ext := tape.make_tabular_ext(backing, keys, opts.dups, nrows, allocator, seed = opts.seed) or_return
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

// Validates an Arrow IPC File or Stream without allocating a `tape.Document`
// (compressed inputs still allocate bounded decompression scratch).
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

	dict_slab: [dynamic]u8
	dict_slab.allocator = allocator
	defer delete(dict_slab)
	pdicts: []Prepared_Dict
	defer destroy_prepared_dicts(pdicts, allocator)
	if len(info.dicts) > 0 {
		pdicts = prepare_dicts(src, &info, &dict_slab, &tmp, &zdec, opts.budget, tape.effective_decomp_limit(opts.budget), allocator, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps, seed = opts.seed) or_return
	}

	for &rb in info.batches {
		for &fld, ci in info.schema.fields {
			validate_field_data(src, &rb, &fld, col_offs[ci], lax_utf8, opts.budget, &steps, &scratch, &tmp, allocator, &zdec, opts.dups, opts.seed, pdicts, dict_slab[:]) or_return
		}
	}
	return nil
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

	// Parallel RecordBatch decoding for flat tables with >= 2 batches when a `tape.Runner` is supplied
	// (skipped when `opts.budget.steps != 0` so step accounting stays deterministic).
	if _, rok := tape.runner_ready(opts.runner); !info.schema.has_nested && !info.schema.has_dict && rok && len(info.batches) >= 2 && opts.budget.steps == 0 {
		return build_flat_parallel(src, f, &info, col_offs, opts, tolerated, allocator)
	}

	steps := u64(0)
	mem_limit := tape.effective_decomp_limit(opts.budget)
	flat_nodes: []tape.Node
	flat_nrows, flat_need_counts: int
	flat_ext_bytes: u64
	if !info.schema.has_nested {
		flat_nodes, flat_nrows, flat_need_counts = build.alloc_flat_table_nodes(info.num_rows, len(info.schema.fields), opts.budget, mem_limit, allocator) or_return
		eok: bool
		flat_ext_bytes, eok = tape.tabular_ext_bytes(len(info.schema.fields))
		if !eok || u64(len(flat_nodes)) * size_of(tape.Node) + u64(flat_need_counts) * size_of(tape.Child_Count) + flat_ext_bytes > mem_limit {
			free(raw_data(flat_nodes), allocator)
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	defer if err != nil && raw_data(flat_nodes) != nil {
		free(raw_data(flat_nodes), allocator)
	}
	backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, nil, 0, len(info.batches), opts.budget, allocator, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups, steps = &steps, seed = opts.seed) or_return
	defer {
		destroy_bdata(bdata, allocator)
		delete(name_spans, allocator)
		if err != nil && owns_src && raw_data(backing) != nil {
			free(raw_data(backing), allocator)
		}
	}

	max_nodes := tape.node_limit(opts)

	// Flat scalar table fast path: build compact `Tabular_Ext` (no per-row `.Key` nodes, single allocation).
	if !info.schema.has_nested {
		slab_bytes := u64(len(backing)) if owns_src else 0
		if slab_bytes + u64(len(flat_nodes)) * size_of(tape.Node) + u64(flat_need_counts) * size_of(tape.Child_Count) + flat_ext_bytes > mem_limit {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}

		w := 1
		for &bd in bdata {
			tol, next_w, ferr := fill_flat_batch_nodes(backing, info.schema.fields, col_offs, &bd, flat_nodes, w, lax_utf8, &steps, opts.budget.steps)
			if ferr != nil {
				return {}, ferr
			}
			tolerated ||= tol
			w = next_w
		}

		return finalize_flat_doc(src, backing, owns_src, tolerated, f, &info, col_offs, name_spans, flat_nodes, flat_nrows, opts, allocator)
	}

	// Nested table path (`List` / `Large_List` / `Fixed_Size_List` / `Struct` / `Map`):
	// standard `.Object` + `.Key` nodes (since `Tabular_Ext` only supports flat 1-node cells).
	ncols := len(info.schema.fields)
	if u64(ncols) > (max(u64) - 1) / 2 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	slab_bytes := u64(len(backing)) if owns_src else 0
	if slab_bytes >= mem_limit {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	nrows, min_nodes := build.check_flat_nodes(info.num_rows, 1 + 2 * u64(ncols), opts.budget) or_return
	if min_nodes * size_of(tape.Node) > mem_limit - slab_bytes {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	mem_node_lim := (mem_limit - slab_bytes) / size_of(tape.Node)
	eff_node_lim := min(max_nodes, mem_node_lim)
	init_cap := int(min_nodes)
	nodes_dyn, derr := make([dynamic]tape.Node, 0, init_cap, allocator)
	if derr != nil {
		return {}, derr
	}
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	push_node(&nodes_dyn, tape.Node{kind = .Array, role = .Value, spelling = root_sp}) or_return
	if nrows >= int(tape.MAX_CHILDREN) {
		push_count(&counts_dyn, len(nodes_dyn), {node = tape.ROOT, count = u32(nrows)}, mem_limit, slab_bytes) or_return
	}
	fields := info.schema.fields
	emit_lim := Emit_Limits{
		max_nodes  = max_nodes,
		eff_lim    = eff_node_lim,
		mem_limit  = mem_limit,
		slab_bytes = slab_bytes,
		max_depth  = max_depth,
		max_steps  = opts.budget.steps,
	}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	for &bd in bdata {
		for r in 0 ..< int(bd.length) {
			row_idx := len(nodes_dyn)
			if u64(row_idx) >= eff_node_lim {
				return {}, tape.Exceeded{at = 0, kind = .Nodes if u64(row_idx) >= max_nodes else .Memory}
			}
			push_node(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = row_sp}) or_return
			if ncols >= int(tape.MAX_CHILDREN) {
				push_count(&counts_dyn, len(nodes_dyn), {node = tape.Node_Index(row_idx), count = u32(ncols)}, mem_limit, slab_bytes) or_return
			}
			for &fld, ci in fields {
				if u64(len(nodes_dyn)) >= eff_node_lim {
					return {}, tape.Exceeded{at = 0, kind = .Nodes if u64(len(nodes_dyn)) >= max_nodes else .Memory}
				}
				co := col_offs[ci]
				klo, kn := field_name_span(&fld, name_spans, co.node_lo)
				push_node(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}) or_return
				emit_value_nodes(&nodes_dyn, &counts_dyn, backing, name_spans, &fld, &bd, co.node_lo, co.buf_lo, r, lax_utf8, &tolerated, 2, &steps, &emit_lim) or_return
			}
			nodes_dyn[row_idx].n = u32(len(nodes_dyn) - row_idx)
		}
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	if slab_bytes + u64(len(nodes_dyn)) * size_of(tape.Node) + u64(len(counts_dyn)) * size_of(tape.Child_Count) > mem_limit {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	flags: tape.Doc_Flags
	present: tape.Facts
	if owns_src { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	set_doc_date_flags(&flags, &present, info.schema.has_dates)
	return build.finish_dyn_doc(backing, &owns_src, u64(len(backing)) if owns_src else u64(len(src)), flags, present, f, nodes_dyn[:], counts_dyn[:], opts.dups, opts.seed, allocator)
}
