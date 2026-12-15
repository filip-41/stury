package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Multi-threaded flat-table RowGroup workers for `validate` and `build`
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
	mem_cap := effective_decomp_limit(opts.budget)
	if total_nodes_u64 * size_of(tape.Node) > mem_cap {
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

	RG_Result :: struct {
		slab:      []u8,
		tolerated: bool,
		saw_date:  bool,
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
		stride := 1 + ncols
		row_base := c.row_starts[idx]
		row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
		#no_bounds_check for r in 0 ..< rg_rows {
			c.nodes[1 + (row_base + r) * stride] = {n = u32(stride), kind = .Object, role = .Value, spelling = row_sp}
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
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)
		col_tmp, cerr := make([]tape.Node, rg_rows, c.allocator)
		if cerr != nil {
			res.err = cerr
			return
		}
		defer delete(col_tmp, c.allocator)

		tol := false
		saw_date := false
		steps := u64(0)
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
				&saw_date,
			); derr != nil {
				res.err = derr
				return
			}
			#no_bounds_check for r in 0 ..< rg_rows {
				c.nodes[1 + (row_base + r) * stride + 1 + ci] = col_tmp[r]
			}
		}
		res.tolerated = tol
		res.saw_date = saw_date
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
	saw_date := false
	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		tolerated ||= rr.tolerated
		saw_date ||= rr.saw_date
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
		key_nodes[ci] = {lo = off, n = u32(len(lf.elem.name)), kind = .String, role = .Key, spelling = key_spelling_for(lf.elem.name_invalid_utf8)}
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

	counts, cerr := tape.alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	ext, eerr := tape.make_tabular_ext(owned_src, key_nodes, opts.dups, nrows, allocator, seed = opts.seed)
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
	mark_parquet_dates(&doc, tree_has_dates(tree), saw_date)
	return doc, nil
}
