package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Apache Parquet top-level readers: `validate`, serial and parallel RowGroup `build` (flat & nested),
// `Tabular_Ext` builder, and zero-copy `find`.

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

	slab := make([dynamic]u8, allocator)
	defer delete(slab)

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)
	for &lf, ci in tree.leaves {
		lo := slab_append_checked(&slab, transmute([]u8)lf.elem.name, opts.budget, 0) or_return
		key_nodes[ci] = {lo = lo, n = u32(len(lf.elem.name)), kind = .String, role = .Key, spelling = elem_key_spelling(lf.elem)}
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
	exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	if len(slab) > 0 { copy(exact_src, slab[:]) }
	owned_src := exact_src[:len(slab)]
	defer if err != nil { free(raw_data(owned_src), allocator) }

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

// Multi-threaded RowGroup build for flat tables using `opts.runner` (`tape.fan_each`).
// Each worker independently decompresses & decodes its RowGroup into disjoint `nodes` ranges
// and its own private slab, then slabs are merged deterministically in RowGroup order.
@(private, require_results)
build_flat_parallel :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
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

	nrg := len(meta.row_groups)
	row_starts, rserr := make([]int, nrg, allocator)
	if rserr != nil { return {}, rserr }
	defer delete(row_starts, allocator)
	acc := 0
	for &rg, rgi in meta.row_groups {
		row_starts[rgi] = acc
		acc += int(rg.num_rows)
	}

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	root_sp := u16(min(nrows, int(tape.MAX_CHILDREN)))
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	#no_bounds_check for r in 0 ..< nrows {
		nodes[1 + r * (1 + ncols)] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
	}

	RG_Result :: struct {
		slab:      []u8,
		tolerated: bool,
		err:       tape.Error,
	}
	results, res_err := make([]RG_Result, nrg, allocator)
	if res_err != nil { return {}, res_err }
	defer {
		for &rr in results {
			if raw_data(rr.slab) != nil {
				free(raw_data(rr.slab), allocator)
			}
		}
		delete(results, allocator)
	}

	Par_Ctx :: struct {
		src:        []u8,
		meta:       ^File_Meta_Data,
		tree:       ^Schema_Tree,
		row_starts: []int,
		nodes:      []tape.Node,
		results:    []RG_Result,
		budget:     tape.Budget,
		lax_utf8:   bool,
		allocator:  runtime.Allocator,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	pctx := Par_Ctx{
		src        = src,
		meta       = meta,
		tree       = tree,
		row_starts = row_starts,
		nodes      = nodes,
		results    = results,
		budget     = opts.budget,
		lax_utf8   = .Invalid_Utf8 in opts.tolerate,
		allocator  = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, idx: int) {
		c := (^Par_Ctx)(raw_ctx)
		res := &c.results[idx]
		rg := &c.meta.row_groups[idx]
		ncols := len(c.tree.leaves)
		rg_rows := int(rg.num_rows)

		slab := make([dynamic]u8, c.allocator)
		defer delete(slab)
		decomp_buf := make([dynamic]u8, c.allocator)
		defer delete(decomp_buf)
		def_buf := make([dynamic]u32, c.allocator)
		defer delete(def_buf)
		rep_buf := make([dynamic]u32, c.allocator)
		defer delete(rep_buf)
		idx_buf := make([dynamic]u32, c.allocator)
		defer delete(idx_buf)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)
		col_tmp, cerr := make([]tape.Node, rg_rows, c.allocator)
		if cerr != nil {
			res.err = cerr
			return
		}
		defer delete(col_tmp, c.allocator)

		tol := false
		steps := u64(0)
		stride := 1 + ncols
		row_base := c.row_starts[idx]
		for &lf, ci in c.tree.leaves {
			if derr := decode_chunk_pages(
				c.src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				rg_rows,
				&slab,
				col_tmp,
				nil,
				nil,
				c.lax_utf8,
				&tol,
				c.budget,
				&steps,
				&decomp_buf,
				&def_buf,
				&rep_buf,
				&idx_buf,
				nil,
				c.allocator,
				&zdec,
			); derr != nil {
				res.err = derr
				return
			}
			#no_bounds_check for r in 0 ..< rg_rows {
				c.nodes[1 + (row_base + r) * stride + 1 + ci] = col_tmp[r]
			}
		}
		res.tolerated = tol
		if len(slab) > 0 {
			exact, eerr := tape.alloc_exact(len(slab), 8, c.allocator)
			if eerr != nil {
				res.err = eerr
				return
			}
			copy(exact, slab[:])
			res.slab = exact[:len(slab)]
		}
	}

	tape.fan_each(opts.runner, nrg, worker, &pctx)

	tolerated := schema_tolerated
	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		tolerated ||= rr.tolerated
	}

	total_slab := u64(0)
	for &lf in tree.leaves {
		total_slab += u64(len(lf.elem.name))
	}
	for &rr in results {
		total_slab += u64(len(rr.slab))
	}
	if total_slab > u64(max(int)) || (opts.budget.memory > 0 && total_slab + u64(total_nodes) * size_of(tape.Node) > opts.budget.memory) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if merr != nil { return {}, merr }
	defer if err != nil { free(raw_data(merged), allocator) }

	off := u64(0)
	for &lf, ci in tree.leaves {
		copy(merged[off:], lf.elem.name)
		key_nodes[ci] = {lo = off, n = u32(len(lf.elem.name)), kind = .String, role = .Key, spelling = elem_key_spelling(lf.elem)}
		off += u64(len(lf.elem.name))
	}
	stride := 1 + ncols
	for &rr, rgi in results {
		base := off
		if len(rr.slab) > 0 {
			copy(merged[off:], rr.slab)
			off += u64(len(rr.slab))
		}
		lo_node := 1 + row_starts[rgi] * stride
		hi_node := lo_node + int(meta.row_groups[rgi].num_rows) * stride
		#no_bounds_check for k := lo_node; k < hi_node; k += 1 {
			kd := nodes[k].kind
			if kd == .String || kd == .Bytes || kd == .Number {
				nodes[k].lo += base
			}
		}
	}
	owned_src := merged[:int(total_slab)]

	counts, cerr := alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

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

	if opts.budget.memory > 0 && u64(len(slab)) + u64(len(nodes_dyn)) * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	doc_built := false
	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn[:])
	defer if err != nil && !doc_built { free(raw_data(out_nodes), allocator) }

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn[:])
	}
	defer if err != nil && !doc_built && raw_data(out_counts) != nil { free(raw_data(out_counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(len(slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	if len(slab) > 0 { copy(exact_src, slab[:]) }
	owned_src := exact_src[:len(slab)]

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

// ============================================================================
// `find`: Zero-copy Span Lookup (works for UNCOMPRESSED PLAIN unformatted pages;
// explicitly refuses compressed/dictionary/formatted pages where no raw source span exists).
// ============================================================================

@(require_results)
find :: proc(
	src: []u8,
	path: []tape.Step,
	spec := Spec.Parquet,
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

	max_depth := tape.read_depth(opts)
	meta := parse_footer(src, allocator, opts.budget) or_return
	defer destroy_file_meta(&meta)

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	schema_tolerated := false
	check_schema_utf8(meta.schema, lax_utf8, &schema_tolerated) or_return

	tree := build_schema_tree(&meta, max_depth, allocator) or_return
	defer destroy_schema_tree(&tree)
	return find_in_meta(src, &meta, &tree, path, f, opts, allocator)
}

@(private, require_results)
find_in_meta :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	path: []tape.Step,
	f: ^tape.Format,
	opts: Options,
	allocator: runtime.Allocator,
) -> (ans: tape.Span_Answer, err: tape.Error) {
	if !tree.is_flat {
		return {}, fault_at(0, .Not_Addressable)
	}
	if opts.dups == .Refuse && tree_has_duplicate_column(tree) {
		return {}, fault_at(0, .Duplicate_Column)
	}
	if len(path) == 0 {
		return {lo = 0, hi = u64(len(src)), kind = .Array, outcome = .Found}, nil
	}

	row_idx: i64
	#partial switch s0 in path[0] {
	case tape.Index:
		resolved, ok := tape.index_in(i64(s0), u64(meta.num_rows))
		if !ok { return {outcome = .Missing}, nil }
		row_idx = i64(resolved)
	case tape.All:
		if meta.num_rows == 0 { return {outcome = .Missing}, nil }
		row_idx = 0
	case tape.Name:
		return {kind = .Array, outcome = .Wrong_Kind}, nil
	case:
		return {}, tape.Bad_Option{"path"}
	}

	target_rgi := -1
	local_row := 0
	acc := i64(0)
	for &rg, rgi in meta.row_groups {
		if row_idx < acc + rg.num_rows {
			target_rgi = rgi
			local_row = int(row_idx - acc)
			break
		}
		acc += rg.num_rows
	}
	if target_rgi < 0 { return {outcome = .Missing}, nil }
	if len(path) == 1 {
		return {kind = .Object, outcome = .Found}, nil
	}

	cname, is_name := path[1].(tape.Name)
	if !is_name { return {kind = .Object, outcome = .Wrong_Kind}, nil }

	dups := tape.read_dups(f, opts.dups)
	ci := -1
	for &lf, i in tree.leaves {
		if elem_name_equals(lf.elem, string(cname)) {
			ci = i
			if dups == .First { break }
		}
	}
	if ci < 0 { return {outcome = .Missing}, nil }

	rg := &meta.row_groups[target_rgi]
	cc := &rg.columns[ci]
	if len(cc.file_path) > 0 {
		return {}, fault_at(0, .Not_Addressable)
	}
	if !cc.has_meta { return {}, fault_at(0, .Bad_Page) }
	cm := &cc.meta_data
	if cm.codec != .Uncompressed {
		return {}, fault_at(u64(max(cm.data_page_offset, 0)), .Not_Addressable)
	}
	se := tree.leaves[ci].elem
	if needs_logical_int_format(se) || is_decimal_col(se) || is_uuid_col(se) {
		return {}, fault_at(u64(max(cm.data_page_offset, 0)), .Not_Addressable)
	}

	start_off := cm.data_page_offset
	if cm.has_dictionary_page && cm.dictionary_page_offset > 0 && cm.dictionary_page_offset < start_off {
		start_off = cm.dictionary_page_offset
	}
	if start_off < 4 || cm.data_page_offset < 4 || cm.data_page_offset > i64(len(src)) ||
		cm.total_compressed_size < 0 || cm.total_compressed_size > i64(len(src)) - start_off {
		return {}, fault_at(u64(max(start_off, 0)), .Bad_Page)
	}
	pos := int(cm.data_page_offset)
	end := int(start_off + cm.total_compressed_size)
	if pos < 4 || pos > end { return {}, fault_at(u64(max(pos, 0)), .Bad_Page) }

	is_optional := se.repetition == .Optional
	is_utf8 := schema_element_is_utf8(se)
	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	num_sp := num_spelling_for(se)
	mem_limit := effective_decomp_limit(opts.budget)
	seen := i64(0)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)

	for pos < end {
		ph, hlen := decode_page_header(src[pos:end], u64(pos)) or_return
		if hlen <= 0 { return {}, fault_at(u64(pos), .Bad_Page) }
		pos += hlen
		csize := int(ph.compressed_page_size)
		if csize < 0 || csize > end - pos { return {}, fault_at(u64(pos), .Bad_Page) }
		payload_off := pos
		payload := src[pos:][:csize]
		pos += csize

		nv: int
		p := 0
		val_idx := 0
		is_null := false

		if ph.type == .Data_Page && ph.has_data_v1 {
			nv = int(ph.data_v1.num_values)
			if nv < 0 { return {}, fault_at(u64(payload_off), .Bad_Page) }
			if i64(local_row) >= seen + i64(nv) {
				seen += i64(nv)
				continue
			}
			if ph.data_v1.encoding != .Plain {
				return {}, fault_at(u64(payload_off), .Not_Addressable)
			}
			in_page := int(i64(local_row) - seen)
			val_idx = in_page
			if is_optional {
				if u64(nv) > mem_limit / size_of(u32) {
					return {}, tape.Exceeded{at = u64(payload_off), kind = .Memory}
				}
				if rerr := non_zero_resize(&def_buf, nv); rerr != nil { return {}, rerr }
				decode_level_v1(payload, &p, ph.data_v1.definition_level_encoding, 1, nv, def_buf[:nv], u64(payload_off)) or_return
				if def_buf[in_page] == 0 {
					is_null = true
				} else {
					val_idx = 0
					for k in 0 ..< in_page {
						if def_buf[k] != 0 { val_idx += 1 }
					}
				}
			}
		} else if ph.type == .Data_Page_V2 && ph.has_data_v2 {
			v2 := &ph.data_v2
			nv = int(v2.num_values)
			if nv < 0 { return {}, fault_at(u64(payload_off), .Bad_Page) }
			if i64(local_row) >= seen + i64(nv) {
				seen += i64(nv)
				continue
			}
			if v2.encoding != .Plain {
				return {}, fault_at(u64(payload_off), .Not_Addressable)
			}
			rep_len := int(v2.repetition_levels_byte_length)
			def_len := int(v2.definition_levels_byte_length)
			if rep_len < 0 || def_len < 0 || rep_len > len(payload) || def_len > len(payload) - rep_len {
				return {}, fault_at(u64(payload_off), .Bad_Page)
			}
			in_page := int(i64(local_row) - seen)
			val_idx = in_page
			if is_optional {
				if u64(nv) > mem_limit / size_of(u32) {
					return {}, tape.Exceeded{at = u64(payload_off), kind = .Memory}
				}
				if rerr := non_zero_resize(&def_buf, nv); rerr != nil { return {}, rerr }
				if !rle_decode(def_buf[:nv], payload[rep_len:][:def_len], 1) {
					return {}, fault_at(u64(payload_off), .Bad_Rle)
				}
				for v in def_buf[:nv] {
					if v > 1 { return {}, fault_at(u64(payload_off), .Bad_Rle) }
				}
				if def_buf[in_page] == 0 {
					is_null = true
				} else {
					val_idx = 0
					for k in 0 ..< in_page {
						if def_buf[k] != 0 { val_idx += 1 }
					}
				}
			}
			p = rep_len + def_len
		} else {
			continue
		}

		if is_null {
			if len(path) > 2 {
				return {kind = .Null, outcome = .Wrong_Kind}, nil
			}
			return {kind = .Null, outcome = .Found}, nil
		}

		vals := payload[p:]
		vals_off := u64(payload_off + p)
		found_ans: tape.Span_Answer
		#partial switch se.phys_type {
		case .Boolean:
			if (val_idx >> 3) >= len(vals) { return {}, fault_at(vals_off, .Bad_Data) }
			bit := (vals[val_idx >> 3] >> uint(val_idx & 7)) & 1 != 0
			found_ans = {lo = vals_off + u64(val_idx >> 3), hi = vals_off + u64(val_idx >> 3), kind = .True if bit else .False, outcome = .Found}
		case .Int32, .Float:
			if u64(val_idx) >= u64(len(vals)) / 4 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 4
			found_ans = {lo = vals_off + off, hi = vals_off + off + 4, kind = .Number, outcome = .Found, spelling = num_sp}
		case .Int64, .Double:
			if u64(val_idx) >= u64(len(vals)) / 8 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 8
			found_ans = {lo = vals_off + off, hi = vals_off + off + 8, kind = .Number, outcome = .Found, spelling = num_sp}
		case .Int96:
			if u64(val_idx) >= u64(len(vals)) / 12 { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * 12
			found_ans = {lo = vals_off + off, hi = vals_off + off + 12, kind = .Bytes, outcome = .Found}
		case .Byte_Array:
			vp := 0
			matched := false
			for k := 0; k <= val_idx; k += 1 {
				if vp + 4 > len(vals) { return {}, fault_at(vals_off, .Bad_Data) }
				blen := u64(u32(intrinsics.unaligned_load((^u32le)(raw_data(vals)[vp:]))))
				vp += 4
				if blen > u64(len(vals) - vp) { return {}, fault_at(vals_off, .Bad_Data) }
				if k == val_idx {
					sp := u16(0)
					tol := false
					if is_utf8 && blen > 0 && !kernel.utf8_valid(vals[vp:][:int(blen)]) {
						if !lax_utf8 {
							return {}, fault_at(vals_off + u64(vp), .Invalid_Utf8)
						}
						sp = tape.SPELLING_DECODE | tape.SPELLING_LAX
						tol = true
					}
					found_ans = {lo = vals_off + u64(vp), hi = vals_off + u64(vp) + blen, kind = .String if is_utf8 else .Bytes, outcome = .Found, spelling = sp, tolerated = tol}
					matched = true
					break
				}
				vp += int(blen)
			}
			if !matched { return {}, fault_at(vals_off, .Bad_Data) }
		case .Fixed_Len_Byte_Array:
			w := int(se.type_length)
			if w <= 0 || u64(val_idx) >= u64(len(vals)) / u64(w) { return {}, fault_at(vals_off, .Bad_Data) }
			off := u64(val_idx) * u64(w)
			found_ans = {lo = vals_off + off, hi = vals_off + off + u64(w), kind = .Bytes, outcome = .Found}
		case:
			return {}, fault_at(vals_off, .Unsupported_Type)
		}
		if tree.leaves[ci].elem.name_invalid_utf8 {
			found_ans.tolerated = true
		}
		if len(path) > 2 {
			return {kind = found_ans.kind, outcome = .Wrong_Kind}, nil
		}
		return found_ans, nil
	}
	return {outcome = .Missing}, nil
}
