package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Parquet top-level `validate` and serial `build`.

// Shared option/footer/schema preamble for top-level `validate` and `build`.
@(private = "file", require_results)
prepare_read :: proc(
	src: []u8,
	spec: Spec,
	opts: Options,
	is_validate: bool,
	allocator: runtime.Allocator,
) -> (f: ^tape.Format, meta: File_Meta_Data, tree: Schema_Tree, schema_tolerated: bool, has_dup: bool, steps: u64, err: tape.Error) {
	if spec > max(Spec) { return nil, {}, {}, false, false, 0, tape.Bad_Option{"spec"} }
	f = &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil { return nil, {}, {}, false, false, 0, e }
	if is_validate && !tape.validate_dups(f, opts) { return nil, {}, {}, false, false, 0, tape.Bad_Option{"dups"} }
	if opts.pieces != nil { return nil, {}, {}, false, false, 0, tape.Bad_Option{"pieces"} }
	meta, tree, schema_tolerated, has_dup, steps = open_validated_meta(src, opts, tape.read_depth(opts), allocator) or_return
	return f, meta, tree, schema_tolerated, has_dup, steps, nil
}

@(private, require_results)
reserve_slab_hint :: proc(
	slab: ^[dynamic]u8,
	src_len: int,
	mem_limit: u64,
	fixed_bytes: u64,
	base_name_bytes: u64,
	row_groups: []Row_Group,
	sel_rgs: []int,
	keep_cols: []bool,
) -> runtime.Allocator_Error {
	hint := base_name_bytes
	add_sat :: #force_inline proc "contextless" (a, b: u64) -> u64 {
		return max(u64) if b > max(u64) - a else a + b
	}
	if sel_rgs != nil {
		for rgi in sel_rgs {
			for &cc, ci in row_groups[rgi].columns {
				if (keep_cols == nil || (ci < len(keep_cols) && keep_cols[ci])) && cc.has_meta && cc.meta_data.total_uncompressed_size > 0 {
					hint = add_sat(hint, u64(cc.meta_data.total_uncompressed_size))
				}
			}
		}
	} else {
		for &rg in row_groups {
			for &cc, ci in rg.columns {
				if (keep_cols == nil || (ci < len(keep_cols) && keep_cols[ci])) && cc.has_meta && cc.meta_data.total_uncompressed_size > 0 {
					hint = add_sat(hint, u64(cc.meta_data.total_uncompressed_size))
				}
			}
		}
	}
	src_cap := u64(src_len) * 8 if u64(src_len) <= max(u64) / 8 else max(u64)
	if hint > src_cap { hint = src_cap }
	avail := mem_limit - min(fixed_bytes, mem_limit)
	if hint > avail { hint = avail }
	if hint > 32 << 20 { hint = 32 << 20 }
	if hint > u64(max(int)) { hint = 0 }
	if hint > 0 {
		return non_zero_reserve(slab, int(hint))
	}
	return nil
}

// Validates a Parquet buffer (`validate`) without allocating a `tape.Document`.
@(require_results)
validate :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> tape.Error {
	_, meta, tree, tolerated, _, steps := prepare_read(src, spec, opts, true, allocator) or_return
	defer destroy_file_meta(&meta)
	defer destroy_schema_tree(&tree)
	max_depth := tape.read_depth(opts)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	_, rok := tape.runner_ready(opts.runner)

	if tree.is_flat {
		if _, _, nerr := build.check_flat_nodes(meta.num_rows, 1 + u64(len(tree.leaves)), opts.budget); nerr != nil {
			return nerr
		}
		if rok && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
			return validate_flat_parallel(src, &meta, &tree, opts, lax_utf8, allocator)
		}
		sc: Parquet_Page_Scratch
		init_parquet_page_scratch(&sc, allocator)
		defer destroy_parquet_page_scratch(&sc)

		for &rg in meta.row_groups {
			tape.step_charge(&steps, opts.budget.steps) or_return
			nrows := int(rg.num_rows)
			for &lf, ci in tree.leaves {
				cc := &rg.columns[ci]
				check_flat_chunk_num_values(cc, nrows) or_return
				clear(&sc.slab)
				decode_chunk_pages(
					src, lf.elem, cc, lf.max_def, lf.max_rep, nrows,
					&sc.slab, nil, nil, nil, lax_utf8, &tolerated, opts.budget, &steps, &sc, allocator,
				) or_return
			}
		}
		return nil
	}

	// Nested validation: decode leaves and verify Dremel assembly for every row group.
	ncols_top := len(tree.nodes[tree.root].children)
	if _, _, nerr := build.check_flat_nodes(meta.num_rows, 1 + 2 * u64(ncols_top), opts.budget); nerr != nil {
		return nerr
	}
	if rok && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return validate_nested_parallel(src, &meta, &tree, opts, max_depth, allocator)
	}
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	nodes_tmp := make([dynamic]tape.Node, allocator)
	defer delete(nodes_tmp)
	counts_tmp := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_tmp)
	max_nodes := tape.node_limit(opts)
	name_spans := store_schema_node_names(&tree, &slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)
	base_slab_len := len(slab)
	check_map_dups := opts.dups == .Refuse && tree_has_str_map(&tree)
	dup_spill := make([dynamic]build.Dup_Slot, allocator)
	defer delete(dup_spill)
	total_nodes := u64(1)

	sc: Parquet_Page_Scratch
	init_parquet_page_scratch(&sc, allocator)
	defer destroy_parquet_page_scratch(&sc)
	for &rg in meta.row_groups {
		tape.step_charge(&steps, opts.budget.steps) or_return
		resize(&slab, base_slab_len)
		streams := decode_nested_row_group_leaves(src, &tree, &rg, nil, &slab, lax_utf8, &tolerated, opts.budget, &steps, allocator, nil, &sc) or_return
		defer destroy_leaf_streams(streams, allocator)
		validate_nested_rg_streams(
			&tree, name_spans, streams, int(rg.num_rows), slab[:],
			max_nodes, max_depth, &steps, opts.budget.steps, check_map_dups, opts.budget, opts.seed,
			&nodes_tmp, &counts_tmp, &dup_spill, &total_nodes,
		) or_return
	}
	return nil
}

// Builds a `tape.Document` from a Parquet buffer.
@(require_results)
build :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (doc: tape.Document, err: tape.Error) {
	f, meta, tree, schema_tolerated, has_dup_cols, _ := prepare_read(src, spec, opts, false, allocator) or_return
	defer destroy_file_meta(&meta)
	defer destroy_schema_tree(&tree)
	max_depth := tape.read_depth(opts)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	_, rok := tape.runner_ready(opts.runner)

	if !tree.is_flat {
		return build_nested(src, f, &meta, &tree, opts, max_depth, schema_tolerated, has_dup_cols, allocator)
	}

	// Parallel RowGroup build for flat tables with >= 2 row groups when a `tape.Runner` is supplied.
	if rok && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return build_flat_parallel(src, f, &meta, &tree, opts, schema_tolerated, allocator)
	}

	cols := meta.schema[1:]
	ncols := len(tree.leaves)
	nodes, counts, nrows, need_counts, mem_cap := alloc_flat_build_buffers(&meta, &tree, opts, allocator) or_return
	defer if err != nil {
		free(raw_data(nodes), allocator)
		if raw_data(counts) != nil { free(raw_data(counts), allocator) }
	}
	total_nodes := len(nodes)
	fixed_bytes := u64(total_nodes) * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count)
	names_bytes := u64(0)
	for &se in cols { names_bytes += u64(len(se.name)) }
	if opts.budget.memory > 0 && (fixed_bytes > opts.budget.memory || names_bytes > opts.budget.memory - fixed_bytes) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	reserve_slab_hint(&slab, len(src), mem_cap, fixed_bytes, names_bytes, meta.row_groups, nil, nil) or_return

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)
	if names_bytes > 0 {
		non_zero_resize(&slab, int(names_bytes)) or_return
	}
	_ = init_flat_key_nodes(cols, slab[:], key_nodes, schema_tolerated)

	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	#no_bounds_check for r in 0 ..< nrows {
		nodes[1 + r * (1 + ncols)] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
	}

	sc: Parquet_Page_Scratch
	init_parquet_page_scratch(&sc, allocator)
	defer destroy_parquet_page_scratch(&sc)
	col_tmp := make([dynamic]tape.Node, allocator)
	defer delete(col_tmp)

	tolerated := schema_tolerated
	saw_date := false
	steps := u64(0)
	row_base := 0
	for &rg in meta.row_groups {
		tape.step_charge(&steps, opts.budget.steps) or_return
		rg_rows := int(rg.num_rows)
		if rerr := non_zero_resize(&col_tmp, rg_rows); rerr != nil { return {}, rerr }
		for &lf, ci in tree.leaves {
			cc := &rg.columns[ci]
			check_flat_chunk_num_values(cc, rg_rows) or_return
			decode_chunk_pages(
				src, lf.elem, cc, lf.max_def, lf.max_rep, rg_rows,
				&slab, col_tmp[:rg_rows], nil, nil, lax_utf8, &tolerated, opts.budget, &steps, &sc, allocator, &saw_date,
			) or_return
			stride := 1 + ncols
			#no_bounds_check for r in 0 ..< rg_rows {
				nodes[1 + (row_base + r) * stride + 1 + ci] = col_tmp[r]
			}
		}
		row_base += rg_rows
	}

	if opts.budget.memory > 0 && u64(len(slab)) > opts.budget.memory - fixed_bytes {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	owned_src := slab[:]
	slab = {} // ownership transferred to `doc.src` (freed via `free(raw_data(doc.src), allocator)`)
	defer if err != nil && raw_data(owned_src) != nil { free(raw_data(owned_src), allocator) }
	return finish_flat_doc(owned_src, nodes, counts, key_nodes, f, &tree, opts, nrows, tolerated, saw_date, allocator)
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
	has_dup_cols: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if meta.num_rows < 0 || meta.num_rows > i64(max(int)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if _, rok := tape.runner_ready(opts.runner); rok && len(meta.row_groups) >= 2 && opts.budget.steps == 0 {
		return build_nested_parallel(src, f, meta, tree, opts, max_depth, schema_tolerated, allocator, has_dup_cols = has_dup_cols)
	}
	ncols_top := len(tree.nodes[tree.root].children)
	_, min_nodes := build.check_flat_nodes(meta.num_rows, 1 + 2 * u64(ncols_top), opts.budget) or_return
	if opts.budget.memory > 0 && min_nodes * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	nrows := int(meta.num_rows)
	max_nodes := tape.node_limit(opts)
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
	saw_date := false
	steps := u64(0)

	sc: Parquet_Page_Scratch
	init_parquet_page_scratch(&sc, allocator)
	defer destroy_parquet_page_scratch(&sc)
	for &rg in meta.row_groups {
		tape.step_charge(&steps, opts.budget.steps) or_return
		rg_budget := opts.budget
		if opts.budget.memory > 0 {
			nb := u64(len(nodes_dyn)) * size_of(tape.Node)
			cb := u64(len(counts_dyn)) * size_of(tape.Child_Count)
			used := u64(len(slab)) + nb + cb
			if used > opts.budget.memory {
				return {}, tape.Exceeded{at = 0, kind = .Memory}
			}
			rg_budget.memory = u64(len(slab)) + (opts.budget.memory - used)
		}
		streams := decode_nested_row_group_leaves(src, tree, &rg, nil, &slab, lax_utf8, &tolerated, rg_budget, &steps, allocator, &saw_date, &sc) or_return
		defer destroy_leaf_streams(streams, allocator)
		for _ in 0 ..< int(rg.num_rows) {
			emit_nested_row(tree, name_spans, streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &steps, opts.budget.steps, nil, false, opts.budget.memory, u64(len(slab))) or_return
		}
		verify_streams_consumed(streams) or_return
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))

	owned_src := slab[:]
	owned_nodes := nodes_dyn[:]
	owned_counts := counts_dyn[:]
	slab = {}
	nodes_dyn = {}
	counts_dyn = {}
	return finish_owned_nested_doc(owned_src, owned_nodes, owned_counts, f, opts, tolerated, tree_has_dates(tree), saw_date, has_dup_cols || tree_has_str_map(tree), allocator)
}

@(private, require_results)
finish_owned_nested_doc :: proc(
	owned_src: []u8,
	owned_nodes: []tape.Node,
	owned_counts: []tape.Child_Count,
	f: ^tape.Format,
	opts: Options,
	tolerated: bool,
	has_dates: bool,
	saw_date: bool,
	has_dup_risk: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	doc_built := false
	defer if err != nil && !doc_built {
		if raw_data(owned_src) != nil { free(raw_data(owned_src), allocator) }
		if raw_data(owned_nodes) != nil { free(raw_data(owned_nodes), allocator) }
		if raw_data(owned_counts) != nil { free(raw_data(owned_counts), allocator) }
	}
	if opts.budget.memory > 0 {
		nb := u64(len(owned_nodes)) * size_of(tape.Node)
		cb := u64(len(owned_counts)) * size_of(tape.Child_Count)
		if nb > opts.budget.memory || cb > opts.budget.memory - nb || u64(len(owned_src)) > opts.budget.memory - nb - cb {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	counts := owned_counts
	if len(counts) == 0 && raw_data(counts) != nil {
		free(raw_data(counts), allocator)
		counts = nil
	}
	flags := tape.Doc_Flags{.Owns_Src}
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = owned_src,
		nodes      = owned_nodes,
		format     = f,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	doc_built = true
	if has_dup_risk {
		if derr := build.builder_dups(&doc, opts.dups, nil, opts.seed); derr != nil {
			if opts.dups == .Refuse {
				if ft, ok := derr.(tape.Fault); ok && ft.kind == .Duplicate_Key {
					return {}, fault_at(0, .Duplicate_Column)
				}
			}
			return {}, derr
		}
	}
	mark_parquet_dates(&doc, has_dates, saw_date && (.Dropped not_in doc.flags), saw_date && (.Dropped in doc.flags))
	return doc, nil
}
