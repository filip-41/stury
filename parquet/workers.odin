package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Multi-threaded RowGroup workers for `validate`, `build_nested`, and `scan_nested`
// using `opts.runner` (`tape.fan_each`) and `hook.Locked_Allocator`.

@(private, require_results)
validate_flat_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	lax_utf8: bool,
	allocator: runtime.Allocator,
) -> tape.Error {
	nrg := len(meta.row_groups)
	errs, eerr := make([]tape.Error, nrg, allocator)
	if eerr != nil { return eerr }
	defer delete(errs, allocator)

	Val_Flat_Ctx :: struct {
		src:       []u8,
		meta:      ^File_Meta_Data,
		tree:      ^Schema_Tree,
		errs:      []tape.Error,
		budget:    tape.Budget,
		lax_utf8:  bool,
		allocator: runtime.Allocator,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	vctx := Val_Flat_Ctx{
		src       = src,
		meta      = meta,
		tree      = tree,
		errs      = errs,
		budget    = opts.budget,
		lax_utf8  = lax_utf8,
		allocator = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, idx: int) {
		c := (^Val_Flat_Ctx)(raw_ctx)
		rg := &c.meta.row_groups[idx]
		if rg.num_rows < 0 || rg.num_rows > i64(max(int)) {
			c.errs[idx] = tape.Exceeded{at = 0, kind = .Memory}
			return
		}
		nrows := int(rg.num_rows)
		mem_limit := effective_decomp_limit(c.budget)
		if u64(nrows) > mem_limit / size_of(tape.Node) {
			c.errs[idx] = tape.Exceeded{at = 0, kind = .Memory}
			return
		}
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
		col_nodes, cnerr := make([]tape.Node, nrows, c.allocator)
		if cnerr != nil {
			c.errs[idx] = cnerr
			return
		}
		defer delete(col_nodes, c.allocator)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)

		tol := false
		steps := u64(0)
		for &lf, ci in c.tree.leaves {
			clear(&slab)
			if derr := decode_chunk_pages(
				c.src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				nrows,
				&slab,
				col_nodes,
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
				c.errs[idx] = derr
				return
			}
		}
	}

	tape.fan_each(opts.runner, nrg, worker, &vctx)

	for e in errs {
		if e != nil {
			return e
		}
	}
	return nil
}

@(private, require_results)
validate_nested_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	max_depth: u64,
	lax_utf8: bool,
	allocator: runtime.Allocator,
) -> tape.Error {
	base_slab := make([dynamic]u8, allocator)
	defer delete(base_slab)
	name_spans := store_schema_node_names(tree, &base_slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)

	nrg := len(meta.row_groups)
	errs, eerr := make([]tape.Error, nrg, allocator)
	if eerr != nil { return eerr }
	defer delete(errs, allocator)

	Val_Nested_Ctx :: struct {
		src:            []u8,
		meta:           ^File_Meta_Data,
		tree:           ^Schema_Tree,
		base_slab:      []u8,
		name_spans:     []Buf_Span,
		errs:           []tape.Error,
		budget:         tape.Budget,
		max_nodes:      u64,
		max_depth:      u64,
		lax_utf8:       bool,
		check_map_dups: bool,
		allocator:      runtime.Allocator,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	vctx := Val_Nested_Ctx{
		src            = src,
		meta           = meta,
		tree           = tree,
		base_slab      = base_slab[:],
		name_spans     = name_spans,
		errs           = errs,
		budget         = opts.budget,
		max_nodes      = u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1,
		max_depth      = max_depth,
		lax_utf8       = lax_utf8,
		check_map_dups = opts.dups == .Refuse && tree_has_str_map(tree),
		allocator      = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, idx: int) {
		c := (^Val_Nested_Ctx)(raw_ctx)
		rg := &c.meta.row_groups[idx]

		slab := make([dynamic]u8, c.allocator)
		defer delete(slab)
		if len(c.base_slab) > 0 {
			if _, aerr := append(&slab, ..c.base_slab); aerr != nil {
				c.errs[idx] = aerr
				return
			}
		}
		nodes_tmp := make([dynamic]tape.Node, c.allocator)
		defer delete(nodes_tmp)
		counts_tmp := make([dynamic]tape.Child_Count, c.allocator)
		defer delete(counts_tmp)
		dup_spill := make([dynamic]Row_Dup_Slot, c.allocator)
		defer delete(dup_spill)

		tol := false
		steps := u64(0)
		streams, serr := decode_nested_row_group_leaves(c.src, c.tree, rg, nil, &slab, c.lax_utf8, &tol, c.budget, &steps, nil, c.allocator)
		if serr != nil {
			c.errs[idx] = serr
			return
		}
		defer destroy_leaf_streams(streams, c.allocator)

		for _ in 0 ..< int(rg.num_rows) {
			clear(&nodes_tmp)
			clear(&counts_tmp)
			if eerr := emit_nested_row(c.tree, c.name_spans, streams, &nodes_tmp, &counts_tmp, c.max_nodes, c.max_depth, &steps, 0); eerr != nil {
				c.errs[idx] = eerr
				return
			}
			if c.check_map_dups {
				if derr := validate_row_no_dup_keys(slab[:], nodes_tmp[:], &steps, c.budget, &dup_spill); derr != nil {
					c.errs[idx] = derr
					return
				}
			}
		}
		if verr := verify_streams_consumed(streams); verr != nil {
			c.errs[idx] = verr
			return
		}
	}

	tape.fan_each(opts.runner, nrg, worker, &vctx)

	for e in errs {
		if e != nil {
			return e
		}
	}
	return nil
}

@(private)
Nested_RG_Result :: struct {
	slab:          []u8,
	nodes:         [dynamic]tape.Node,
	counts:        [dynamic]tape.Child_Count,
	rows_returned: int,
	stats:         Scan_Stats,
	tolerated:     bool,
	err:           tape.Error,
}

@(private, require_results)
merge_nested_rg_results :: proc(
	results: []Nested_RG_Result,
	base_slab: []u8,
	f: ^tape.Format,
	opts: Options,
	max_nodes: u64,
	schema_tolerated: bool,
	total_rows: int,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	base_slab_len := len(base_slab)
	has_root_count := total_rows >= int(tape.MAX_CHILDREN)
	total_nodes := u64(1)
	total_counts := 1 if has_root_count else 0
	total_slab := u64(base_slab_len)
	tolerated := schema_tolerated

	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		tolerated ||= rr.tolerated
		total_nodes += u64(len(rr.nodes))
		total_counts += len(rr.counts)
		total_slab += u64(len(rr.slab))
	}
	if total_nodes > max_nodes || total_nodes > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_slab > u64(max(int)) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	if opts.budget.memory > 0 && total_slab + total_nodes * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	doc_built := false
	nodes_raw, nerr := tape.alloc_exact(int(total_nodes) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:int(total_nodes)]
	defer if err != nil && !doc_built { free(raw_data(out_nodes), allocator) }

	out_counts: []tape.Child_Count
	if total_counts > 0 {
		craw, cerr := tape.alloc_exact(total_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:total_counts]
	}
	defer if err != nil && !doc_built && raw_data(out_counts) != nil { free(raw_data(out_counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	defer if err != nil && !doc_built { free(raw_data(exact_src), allocator) }

	if base_slab_len > 0 {
		copy(exact_src[:base_slab_len], base_slab)
	}
	root_sp := u16(min(total_rows, int(tape.MAX_CHILDREN)))
	out_nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}
	count_off := 0
	if has_root_count {
		out_counts[0] = {node = tape.ROOT, count = u32(total_rows)}
		count_off = 1
	}

	slab_off := u64(base_slab_len)
	node_off := 1
	for &rr in results {
		slab_delta := slab_off - u64(base_slab_len)
		if len(rr.slab) > 0 {
			copy(exact_src[slab_off:], rr.slab)
			slab_off += u64(len(rr.slab))
		}
		if len(rr.nodes) > 0 {
			dst_slice := out_nodes[node_off:][:len(rr.nodes)]
			copy(dst_slice, rr.nodes[:])
			if slab_delta > 0 {
				#no_bounds_check for &nd in dst_slice {
					kd := nd.kind
					if (kd == .String || kd == .Bytes || kd == .Number) && nd.lo >= u64(base_slab_len) &&
						!(base_slab_len == 0 && nd.role == .Key && nd.n == 0) {
						nd.lo += slab_delta
					}
				}
			}
		}
		for cc in rr.counts {
			out_counts[count_off] = {node = tape.Node_Index(u32(node_off) + u32(cc.node)), count = cc.count}
			count_off += 1
		}
		node_off += len(rr.nodes)
	}

	owned_src := exact_src[:int(total_slab)]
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

@(private, require_results)
build_nested_parallel :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	max_depth: u64,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	nrows := int(meta.num_rows)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	base_slab := make([dynamic]u8, allocator)
	defer delete(base_slab)
	name_spans := store_schema_node_names(tree, &base_slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)

	nrg := len(meta.row_groups)
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	results, rerr := make([]Nested_RG_Result, nrg, allocator)
	if rerr != nil { return {}, rerr }
	defer {
		for &rr in results {
			if raw_data(rr.slab) != nil {
				free(raw_data(rr.slab), allocator)
			}
			delete(rr.nodes)
			delete(rr.counts)
		}
		delete(results, allocator)
	}

	Par_Nested_Ctx :: struct {
		src:        []u8,
		meta:       ^File_Meta_Data,
		tree:       ^Schema_Tree,
		base_slab:  []u8,
		name_spans: []Buf_Span,
		results:    []Nested_RG_Result,
		budget:     tape.Budget,
		max_nodes:  u64,
		max_depth:  u64,
		lax_utf8:   bool,
		allocator:  runtime.Allocator,
	}

	pctx := Par_Nested_Ctx{
		src        = src,
		meta       = meta,
		tree       = tree,
		base_slab  = base_slab[:],
		name_spans = name_spans,
		results    = results,
		budget     = opts.budget,
		max_nodes  = max_nodes - 1 if max_nodes > 0 else 0,
		max_depth  = max_depth,
		lax_utf8   = .Invalid_Utf8 in opts.tolerate,
		allocator  = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, idx: int) {
		c := (^Par_Nested_Ctx)(raw_ctx)
		res := &c.results[idx]
		rg := &c.meta.row_groups[idx]

		slab := make([dynamic]u8, c.allocator)
		defer delete(slab)
		if len(c.base_slab) > 0 {
			if _, aerr := append(&slab, ..c.base_slab); aerr != nil {
				res.err = aerr
				return
			}
		}

		tol := false
		steps := u64(0)
		streams, serr := decode_nested_row_group_leaves(c.src, c.tree, rg, nil, &slab, c.lax_utf8, &tol, c.budget, &steps, nil, c.allocator)
		if serr != nil {
			res.err = serr
			return
		}
		defer destroy_leaf_streams(streams, c.allocator)

		nodes_dyn := make([dynamic]tape.Node, c.allocator)
		counts_dyn := make([dynamic]tape.Child_Count, c.allocator)
		for _ in 0 ..< int(rg.num_rows) {
			if eerr := emit_nested_row(c.tree, c.name_spans, streams, &nodes_dyn, &counts_dyn, c.max_nodes, c.max_depth, &steps, 0); eerr != nil {
				delete(nodes_dyn)
				delete(counts_dyn)
				res.err = eerr
				return
			}
		}
		if verr := verify_streams_consumed(streams); verr != nil {
			delete(nodes_dyn)
			delete(counts_dyn)
			res.err = verr
			return
		}
		rg_slab_len := len(slab) - len(c.base_slab)
		if rg_slab_len > 0 {
			exact, eerr := tape.alloc_exact(rg_slab_len, 8, c.allocator)
			if eerr != nil {
				delete(nodes_dyn)
				delete(counts_dyn)
				res.err = eerr
				return
			}
			copy(exact, slab[len(c.base_slab):])
			res.slab = exact[:rg_slab_len]
		}
		res.nodes = nodes_dyn
		res.counts = counts_dyn
		res.tolerated = tol
	}

	tape.fan_each(opts.runner, nrg, worker, &pctx)

	return merge_nested_rg_results(results, base_slab[:], f, opts, max_nodes, schema_tolerated, nrows, allocator)
}

@(private, require_results)
scan_nested_parallel :: proc(
	src: []u8,
	f: ^tape.Format,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	sel_rgs: []int,
	decode_leaves: []bool,
	kept_indices: []int,
	rows_pruned: bool,
	filter: ^Stat_Filter,
	has_row_filter: bool,
	dups: tape.Duplicates,
	opts: Options,
	max_nodes: u64,
	max_depth: u64,
	schema_tolerated: bool,
	out_stats: ^Scan_Stats,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	base_slab := make([dynamic]u8, allocator)
	defer delete(base_slab)
	name_spans := store_schema_node_names(tree, &base_slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)

	nrg := len(sel_rgs)
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	results, rerr := make([]Nested_RG_Result, nrg, allocator)
	if rerr != nil { return {}, rerr }
	defer {
		for &rr in results {
			if raw_data(rr.slab) != nil {
				free(raw_data(rr.slab), allocator)
			}
			delete(rr.nodes)
			delete(rr.counts)
		}
		delete(results, allocator)
	}

	Scan_Nested_Ctx :: struct {
		src:             []u8,
		meta:            ^File_Meta_Data,
		tree:            ^Schema_Tree,
		sel_rgs:         []int,
		decode_leaves:   []bool,
		kept_indices:    []int,
		rows_pruned:     bool,
		filter:          ^Stat_Filter,
		has_row_filter:  bool,
		dups:            tape.Duplicates,
		base_slab:       []u8,
		name_spans:      []Buf_Span,
		results:         []Nested_RG_Result,
		budget:          tape.Budget,
		max_row_nodes:   u64,
		max_accum_nodes: u64,
		max_depth:       u64,
		lax_utf8:        bool,
		allocator:       runtime.Allocator,
	}

	sctx := Scan_Nested_Ctx{
		src             = src,
		meta            = meta,
		tree            = tree,
		sel_rgs         = sel_rgs,
		decode_leaves   = decode_leaves,
		kept_indices    = kept_indices,
		rows_pruned     = rows_pruned,
		filter          = filter,
		has_row_filter  = has_row_filter,
		dups            = dups,
		base_slab       = base_slab[:],
		name_spans      = name_spans,
		results         = results,
		budget          = opts.budget,
		max_row_nodes   = max_nodes,
		max_accum_nodes = max_nodes - 1 if max_nodes > 0 else 0,
		max_depth       = max_depth,
		lax_utf8        = .Invalid_Utf8 in opts.tolerate,
		allocator       = w_alloc,
	}

	worker :: proc(raw_ctx: rawptr, slot: int) {
		c := (^Scan_Nested_Ctx)(raw_ctx)
		res := &c.results[slot]
		rg := &c.meta.row_groups[c.sel_rgs[slot]]
		res.stats.rows_scanned = rg.num_rows

		slab := make([dynamic]u8, c.allocator)
		defer delete(slab)
		if len(c.base_slab) > 0 {
			if _, aerr := append(&slab, ..c.base_slab); aerr != nil {
				res.err = aerr
				return
			}
		}

		tol := false
		steps := u64(0)
		streams, serr := decode_nested_row_group_leaves(c.src, c.tree, rg, c.decode_leaves, &slab, c.lax_utf8, &tol, c.budget, &steps, &res.stats, c.allocator)
		if serr != nil {
			res.err = serr
			return
		}
		defer destroy_leaf_streams(streams, c.allocator)

		nodes_dyn := make([dynamic]tape.Node, c.allocator)
		counts_dyn := make([dynamic]tape.Child_Count, c.allocator)
		row_nodes := make([dynamic]tape.Node, c.allocator)
		defer delete(row_nodes)
		row_counts := make([dynamic]tape.Child_Count, c.allocator)
		defer delete(row_counts)

		rows_ret := 0
		for _ in 0 ..< int(rg.num_rows) {
			if c.has_row_filter {
				clear(&row_nodes)
				clear(&row_counts)
				if eerr := emit_nested_row(c.tree, c.name_spans, streams, &row_nodes, &row_counts, c.max_row_nodes, c.max_depth, &steps, 0, c.kept_indices, c.rows_pruned); eerr != nil {
					delete(nodes_dyn)
					delete(counts_dyn)
					res.err = eerr
					return
				}
				if !nested_row_matches_filter(slab[:], row_nodes[:], c.filter, c.dups) {
					continue
				}
				base := u32(len(nodes_dyn))
				if u64(base) + u64(len(row_nodes)) > c.max_accum_nodes {
					delete(nodes_dyn)
					delete(counts_dyn)
					res.err = tape.Exceeded{at = 0, kind = .Nodes}
					return
				}
				if _, aerr := append(&nodes_dyn, ..row_nodes[:]); aerr != nil {
					delete(nodes_dyn)
					delete(counts_dyn)
					res.err = aerr
					return
				}
				for rc in row_counts {
					if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.Node_Index(base + u32(rc.node)), count = rc.count}); aerr != nil {
						delete(nodes_dyn)
						delete(counts_dyn)
						res.err = aerr
						return
					}
				}
			} else {
				if eerr := emit_nested_row(c.tree, c.name_spans, streams, &nodes_dyn, &counts_dyn, c.max_accum_nodes, c.max_depth, &steps, 0, c.kept_indices, c.rows_pruned); eerr != nil {
					delete(nodes_dyn)
					delete(counts_dyn)
					res.err = eerr
					return
				}
			}
			rows_ret += 1
		}
		if verr := verify_streams_consumed(streams); verr != nil {
			delete(nodes_dyn)
			delete(counts_dyn)
			res.err = verr
			return
		}
		rg_slab_len := len(slab) - len(c.base_slab)
		if rg_slab_len > 0 {
			exact, eerr := tape.alloc_exact(rg_slab_len, 8, c.allocator)
			if eerr != nil {
				delete(nodes_dyn)
				delete(counts_dyn)
				res.err = eerr
				return
			}
			copy(exact, slab[len(c.base_slab):])
			res.slab = exact[:rg_slab_len]
		}
		res.nodes = nodes_dyn
		res.counts = counts_dyn
		res.rows_returned = rows_ret
		res.tolerated = tol
	}

	tape.fan_each(opts.runner, nrg, worker, &sctx)

	rows_returned := 0
	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		rows_returned += rr.rows_returned
		out_stats.rows_scanned += rr.stats.rows_scanned
		out_stats.compressed_bytes_read += rr.stats.compressed_bytes_read
		out_stats.uncompressed_bytes_decoded += rr.stats.uncompressed_bytes_decoded
	}
	out_stats.rows_returned = i64(rows_returned)

	return merge_nested_rg_results(results, base_slab[:], f, opts, max_nodes, schema_tolerated, rows_returned, allocator)
}
