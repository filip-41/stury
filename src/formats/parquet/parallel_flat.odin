package parquet

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Multi-threaded flat-table RowGroup workers for `validate` and `build`
// using `opts.runner` (`build.fan_workers`), per-worker `Dynamic_Arena`, and `hook.Locked_Allocator`.

@(private)
Parquet_Page_Scratch :: struct {
	slab:       [dynamic]u8,
	decomp_buf: [dynamic]u8,
	def_buf:    [dynamic]u32,
	rep_buf:    [dynamic]u32,
	idx_buf:    [dynamic]u32,
	zdec:       zstd.Decoder,
}

@(private)
init_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch, backing: runtime.Allocator) {
	s.slab.allocator = backing
	s.decomp_buf.allocator = backing
	s.def_buf.allocator = backing
	s.rep_buf.allocator = backing
	s.idx_buf.allocator = backing
	s.zdec.allocator = backing
}

@(private)
reset_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch) {
	build.reset_buf_capped(&s.slab)
	build.reset_buf_capped(&s.decomp_buf)
	build.reset_buf_capped(&s.def_buf)
	build.reset_buf_capped(&s.rep_buf)
	build.reset_buf_capped(&s.idx_buf)
}

@(private)
destroy_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch) {
	delete(s.slab)
	delete(s.decomp_buf)
	delete(s.def_buf)
	delete(s.rep_buf)
	delete(s.idx_buf)
	zstd.decoder_destroy(&s.zdec)
}

// Runs `run_rg(ctx, idx, &ps, rg_alloc)` across `0 ..< count` RowGroups, reusing one `Parquet_Page_Scratch`
// and an optional per-worker `mem.Dynamic_Arena` across all RowGroups claimed by each worker.
@(private)
fan_rg_workers :: #force_inline proc(
	runner: ^tape.Runner,
	count: int,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	w_alloc: runtime.Allocator,
	ctx: ^$C,
	$run_rg: proc(c: ^C, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc: runtime.Allocator),
) {
	if count <= 0 {
		return
	}
	threads := intrinsics.atomic_load_explicit(&runner.threads, .Relaxed) if runner != nil else 0
	workers := min(threads + 1, count)
	Wrap :: struct {
		ctx:       ^C,
		count:     int,
		use_arena: bool,
		w_alloc:   runtime.Allocator,
		claim:     build.Worker_Cursor,
	}
	wrap := Wrap{
		ctx       = ctx,
		count     = count,
		use_arena = budget.memory == 0 && hook.allocator_has_free(allocator),
		w_alloc   = w_alloc,
	}
	worker :: proc(w: ^Wrap, _: int) {
		ps: Parquet_Page_Scratch
		init_parquet_page_scratch(&ps, w.w_alloc)
		defer destroy_parquet_page_scratch(&ps)
		arena: mem.Dynamic_Arena
		if w.use_arena {
			build.worker_arena_init(&arena, w.w_alloc)
		}
		defer if w.use_arena {
			mem.dynamic_arena_destroy(&arena)
		}
		rg_alloc := mem.dynamic_arena_allocator(&arena) if w.use_arena else w.w_alloc
		for {
			idx, ok := build.worker_cursor_next(&w.claim, w.count)
			if !ok {
				return
			}
			run_rg(w.ctx, idx, &ps, rg_alloc)
			reset_parquet_page_scratch(&ps)
			if w.use_arena {
				build.worker_arena_reset(&arena)
			}
		}
	}
	build.fan_workers(runner, workers, &wrap, worker)
}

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
		src:      []u8,
		meta:     ^File_Meta_Data,
		tree:     ^Schema_Tree,
		errs:     []tape.Error,
		budget:   tape.Budget,
		lax_utf8: bool,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	vctx := Val_Flat_Ctx{
		src      = src,
		meta     = meta,
		tree     = tree,
		errs     = errs,
		budget   = opts.budget,
		lax_utf8 = lax_utf8,
	}

	run_rg :: proc(c: ^Val_Flat_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc: runtime.Allocator) {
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
		col_nodes, cnerr := make([]tape.Node, nrows, rg_alloc)
		if cnerr != nil {
			c.errs[idx] = cnerr
			return
		}
		defer delete(col_nodes, rg_alloc)

		tol := false
		steps := u64(0)
		for &lf, ci in c.tree.leaves {
			clear(&ps.slab)
			if derr := decode_chunk_pages(
				c.src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				nrows,
				&ps.slab,
				col_nodes,
				nil,
				nil,
				c.lax_utf8,
				&tol,
				c.budget,
				&steps,
				&ps.decomp_buf,
				&ps.def_buf,
				&ps.rep_buf,
				&ps.idx_buf,
				nil,
				rg_alloc,
				&ps.zdec,
			); derr != nil {
				c.errs[idx] = derr
				return
			}
		}
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, w_alloc, &vctx, run_rg)

	for e in errs {
		if e != nil {
			return e
		}
	}
	return nil
}

// Multi-threaded RowGroup build for flat tables using `opts.runner` (`build.fan_workers`).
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

	RG_Result :: struct #align(tape.CACHE_LINE) {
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

	run_rg :: proc(c: ^Par_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc: runtime.Allocator) {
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

		col_tmp, cerr := make([]tape.Node, rg_rows, rg_alloc)
		if cerr != nil {
			res.err = cerr
			return
		}
		defer delete(col_tmp, rg_alloc)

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
				&ps.slab,
				col_tmp,
				nil,
				nil,
				c.lax_utf8,
				&tol,
				c.budget,
				&steps,
				&ps.decomp_buf,
				&ps.def_buf,
				&ps.rep_buf,
				&ps.idx_buf,
				nil,
				rg_alloc,
				&ps.zdec,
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
		if len(ps.slab) > 0 {
			exact, eerr := tape.alloc_exact(len(ps.slab), 8, c.allocator)
			if eerr != nil {
				res.err = eerr
				return
			}
			copy(exact, ps.slab[:])
			res.slab = exact[:len(ps.slab)]
		}
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, w_alloc, &pctx, run_rg)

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
