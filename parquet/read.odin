package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Parquet top-level readers: `validate`, serial `build` (flat & nested),
// and `alloc_flat_counts`. Parallel RowGroup workers live in `parallel_flat.odin`
// and `parallel_nested.odin`; zero-copy `find` lives in `find.odin`.

// Validates a Parquet buffer (`validate`) without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if spec > max(Spec) { return tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return e }
	if !tape.validate_dups(f, opts) { return tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return tape.Bad_Option{"pieces"} }

	max_depth := tape.read_depth(opts)
	meta := parse_footer(src, allocator, opts.budget) or_return
	defer destroy_file_meta(&meta)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	tolerated := false
	check_schema_utf8(meta.schema, lax_utf8, &tolerated) or_return

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)

	if opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		return fault_at(0, .Duplicate_Column)
	}

	steps := u64(0)

	if tree.is_flat {
		if opts.runner != nil && opts.runner.threads > 0 && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
			return validate_flat_parallel(src, &meta, &tree, opts, lax_utf8, allocator)
		}
		slab := make([dynamic]u8, allocator)
		defer delete(slab)
		decomp_buf := make([dynamic]u8, allocator)
		defer delete(decomp_buf)
		def_buf := make([dynamic]u32, allocator)
		defer delete(def_buf)
		rep_buf := make([dynamic]u32, allocator)
		defer delete(rep_buf)
		idx_buf := make([dynamic]u32, allocator)
		defer delete(idx_buf)
		col_nodes := make([dynamic]tape.Node, allocator)
		defer delete(col_nodes)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)
		mem_limit := effective_decomp_limit(opts.budget)

		for &rg in meta.row_groups {
			if rg.num_rows < 0 || rg.num_rows > i64(max(int)) {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			nrows := int(rg.num_rows)
			if u64(nrows) > mem_limit / size_of(tape.Node) {
				return tape.Exceeded{at = 0, kind = .Memory}
			}
			if rerr := non_zero_resize(&col_nodes, nrows); rerr != nil { return rerr }
			for &lf, ci in tree.leaves {
				clear(&slab)
				decode_chunk_pages(
					src,
					lf.elem,
					&rg.columns[ci],
					lf.max_def,
					lf.max_rep,
					nrows,
					&slab,
					col_nodes[:nrows],
					nil,
					nil,
					lax_utf8,
					&tolerated,
					opts.budget,
					&steps,
					&decomp_buf,
					&def_buf,
					&rep_buf,
					&idx_buf,
					nil,
					allocator,
					&zdec,
				) or_return
			}
		}
		return nil
	}

	// Nested validation: decode leaves and verify Dremel assembly for every row group.
	if opts.runner != nil && opts.runner.threads > 0 && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return validate_nested_parallel(src, &meta, &tree, opts, max_depth, lax_utf8, allocator)
	}
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	nodes_tmp := make([dynamic]tape.Node, allocator)
	defer delete(nodes_tmp)
	counts_tmp := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_tmp)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	name_spans := store_schema_node_names(&tree, &slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)
	base_slab_len := len(slab)
	check_map_dups := opts.dups == .Refuse && tree_has_str_map(&tree)
	dup_spill := make([dynamic]Row_Dup_Slot, allocator)
	defer delete(dup_spill)

	for &rg in meta.row_groups {
		resize(&slab, base_slab_len)
		streams := decode_nested_row_group_leaves(src, &tree, &rg, nil, &slab, lax_utf8, &tolerated, opts.budget, &steps, nil, allocator) or_return
		defer destroy_leaf_streams(streams, allocator)
		for _ in 0 ..< int(rg.num_rows) {
			clear(&nodes_tmp)
			clear(&counts_tmp)
			emit_nested_row(&tree, name_spans, streams, &nodes_tmp, &counts_tmp, max_nodes, max_depth, &steps, opts.budget.steps) or_return
			if check_map_dups {
				validate_row_no_dup_keys(slab[:], nodes_tmp[:], &steps, opts.budget, &dup_spill) or_return
			}
		}
		verify_streams_consumed(streams) or_return
	}
	return nil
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

// ============================================================================
// Full Build (`parquet.build`) -> `tape.Document` (Flat Serial, Flat Parallel, Nested)
// ============================================================================

@(require_results)
build :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	if spec > max(Spec) { return {}, tape.Bad_Option{"spec"} }
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return {}, e }
	if opts.pieces != nil { return {}, tape.Bad_Option{"pieces"} }

	max_depth := tape.read_depth(opts)
	meta := parse_footer(src, allocator, opts.budget) or_return
	defer destroy_file_meta(&meta)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	schema_tolerated := false
	check_schema_utf8(meta.schema, lax_utf8, &schema_tolerated) or_return

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)

	if opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		return {}, fault_at(0, .Duplicate_Column)
	}

	if !tree.is_flat {
		return build_nested(src, f, &meta, &tree, opts, max_depth, schema_tolerated, allocator)
	}

	// Parallel RowGroup build for flat tables with >= 2 row groups when a `tape.Runner` is supplied.
	if opts.runner != nil && opts.runner.threads > 0 && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return build_flat_parallel(src, f, &meta, &tree, opts, schema_tolerated, allocator)
	}

	ncols := len(tree.leaves)
	if meta.num_rows < 0 || meta.num_rows > i64(max(int)) || meta.num_rows > max(i64) / i64(1 + ncols) - 1 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows := int(meta.num_rows)
	total_nodes_u64 := 1 + u64(nrows) * u64(1 + ncols)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes := int(total_nodes_u64)
	if opts.budget.memory > 0 && total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	counts, cerr := alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	slab_hint := u64(0)
	for &lf in tree.leaves { slab_hint += u64(len(lf.elem.name)) }
	for &rg in meta.row_groups {
		for &cc in rg.columns {
			if cc.has_meta && cc.meta_data.total_uncompressed_size > 0 {
				slab_hint += u64(cc.meta_data.total_uncompressed_size)
			}
		}
	}
	mem_cap := effective_decomp_limit(opts.budget)
	src_cap := u64(len(src)) * 8 if u64(len(src)) <= max(u64) / 8 else max(u64)
	if slab_hint > src_cap { slab_hint = src_cap }
	if slab_hint > mem_cap { slab_hint = mem_cap }
	if slab_hint > 32 << 20 { slab_hint = 32 << 20 }
	if slab_hint > u64(max(int)) { slab_hint = 0 }
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	if slab_hint > 0 {
		non_zero_reserve(&slab, int(slab_hint)) or_return
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)
	for &lf, ci in tree.leaves {
		lo := slab_append_checked(&slab, transmute([]u8)lf.elem.name, opts.budget, 0) or_return
		key_nodes[ci] = {lo = lo, n = u32(len(lf.elem.name)), kind = .String, role = .Key, spelling = key_spelling_for(lf.elem.name_invalid_utf8)}
	}

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	#no_bounds_check for r in 0 ..< nrows {
		nodes[1 + r * (1 + ncols)] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
	}

	decomp_buf := make([dynamic]u8, allocator)
	defer delete(decomp_buf)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)
	rep_buf := make([dynamic]u32, allocator)
	defer delete(rep_buf)
	idx_buf := make([dynamic]u32, allocator)
	defer delete(idx_buf)
	col_tmp := make([dynamic]tape.Node, allocator)
	defer delete(col_tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	tolerated := schema_tolerated
	steps := u64(0)
	row_base := 0
	for &rg in meta.row_groups {
		rg_rows := int(rg.num_rows)
		if rerr := non_zero_resize(&col_tmp, rg_rows); rerr != nil { return {}, rerr }
		for &lf, ci in tree.leaves {
			decode_chunk_pages(
				src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				rg_rows,
				&slab,
				col_tmp[:rg_rows],
				nil,
				nil,
				lax_utf8,
				&tolerated,
				opts.budget,
				&steps,
				&decomp_buf,
				&def_buf,
				&rep_buf,
				&idx_buf,
				nil,
				allocator,
				&zdec,
			) or_return
			stride := 1 + ncols
			#no_bounds_check for r in 0 ..< rg_rows {
				nodes[1 + (row_base + r) * stride + 1 + ci] = col_tmp[r]
			}
		}
		row_base += rg_rows
	}

	if opts.budget.memory > 0 && u64(len(slab)) + u64(total_nodes) * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	owned_src := slab[:]
	slab = {} // ownership transferred to `doc.src` (freed via `free(raw_data(doc.src), allocator)`)
	defer if err != nil && raw_data(owned_src) != nil { free(raw_data(owned_src), allocator) }

	ext, eerr := tape.make_tabular_ext(owned_src, key_nodes, opts.dups, nrows, allocator)
	if eerr != nil { return {}, eerr }

	flags := tape.Doc_Flags{.Owns_Src}
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = owned_src,
		nodes      = nodes,
		format     = f,
		ext        = ext,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	return doc, nil
}

@(private, require_results)
build_nested :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	max_depth: u64,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if meta.num_rows < 0 || meta.num_rows > i64(max(int)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.runner != nil && opts.runner.threads > 0 && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return build_nested_parallel(src, f, meta, tree, opts, max_depth, schema_tolerated, allocator)
	}
	nrows := int(meta.num_rows)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	name_spans := store_schema_node_names(tree, &slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)

	nodes_dyn := make([dynamic]tape.Node, allocator)
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_dyn)

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	if _, aerr := append(&nodes_dyn, tape.Node{kind = .Array, role = .Value, spelling = root_sp}); aerr != nil { return {}, aerr }
	if nrows >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(nrows)}); aerr != nil { return {}, aerr }
	}

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	tolerated := schema_tolerated
	steps := u64(0)

	for &rg in meta.row_groups {
		streams := decode_nested_row_group_leaves(src, tree, &rg, nil, &slab, lax_utf8, &tolerated, opts.budget, &steps, nil, allocator) or_return
		defer destroy_leaf_streams(streams, allocator)
		for _ in 0 ..< int(rg.num_rows) {
			emit_nested_row(tree, name_spans, streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &steps, opts.budget.steps) or_return
		}
		verify_streams_consumed(streams) or_return
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))

	return finalize_nested_doc(nodes_dyn[:], counts_dyn[:], slab[:], f, opts, tolerated, allocator)
}

@(private, require_results)
finalize_nested_doc :: proc(
	nodes_src: []tape.Node,
	counts_src: []tape.Child_Count,
	slab_src: []u8,
	f: ^tape.Format,
	opts: Options,
	tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if opts.budget.memory > 0 && u64(len(slab_src)) + u64(len(nodes_src)) * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	doc_built := false
	nodes_raw, nerr := tape.alloc_exact(len(nodes_src) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_src)]
	copy(out_nodes, nodes_src)
	defer if err != nil && !doc_built { free(raw_data(out_nodes), allocator) }

	out_counts: []tape.Child_Count
	if len(counts_src) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_src) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_src)]
		copy(out_counts, counts_src)
	}
	defer if err != nil && !doc_built && raw_data(out_counts) != nil { free(raw_data(out_counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(len(slab_src), 1), 8, allocator)
	if serr != nil { return {}, serr }
	if len(slab_src) > 0 { copy(exact_src, slab_src) }
	owned_src := exact_src[:len(slab_src)]

	flags := tape.Doc_Flags{.Owns_Src}
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = owned_src,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		counts     = out_counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	doc_built = true
	if derr := build.builder_dups(&doc, opts.dups, nil); derr != nil {
		return {}, derr
	}
	return doc, nil
}
