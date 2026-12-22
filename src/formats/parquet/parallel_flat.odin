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
	slab:            [dynamic]u8,
	decomp_buf:      [dynamic]u8,
	def_buf:         [dynamic]u32,
	rep_buf:         [dynamic]u32,
	idx_buf:         [dynamic]u32,
	i64_buf:         [dynamic]i64,
	tmp_buf:         [dynamic]u8,
	pred_page_nodes: [dynamic]tape.Node,
	dict_nodes:      [dynamic]tape.Node,
	dict_pass:       [dynamic]bool,
	pass_scratch:    [dynamic]bool,
	zdec:            zstd.Decoder,
}

@(private)
init_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch, backing: runtime.Allocator) {
	s.slab.allocator = backing
	s.decomp_buf.allocator = backing
	s.def_buf.allocator = backing
	s.rep_buf.allocator = backing
	s.idx_buf.allocator = backing
	s.i64_buf.allocator = backing
	s.tmp_buf.allocator = backing
	s.pred_page_nodes.allocator = backing
	s.dict_nodes.allocator = backing
	s.dict_pass.allocator = backing
	s.pass_scratch.allocator = backing
	s.zdec.allocator = backing
}

@(private)
reset_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch) {
	build.reset_buf_capped(&s.slab)
	build.reset_buf_capped(&s.decomp_buf)
	build.reset_buf_capped(&s.def_buf, 256 << 10)
	build.reset_buf_capped(&s.rep_buf, 256 << 10)
	build.reset_buf_capped(&s.idx_buf, 512 << 10)
	build.reset_buf_capped(&s.i64_buf)
	build.reset_buf_capped(&s.tmp_buf)
	build.reset_buf_capped(&s.pred_page_nodes)
	build.reset_buf_capped(&s.dict_nodes)
	build.reset_buf_capped(&s.dict_pass)
	build.reset_buf_capped(&s.pass_scratch)
}

@(private)
destroy_parquet_page_scratch :: proc(s: ^Parquet_Page_Scratch) {
	delete(s.slab)
	delete(s.decomp_buf)
	delete(s.def_buf)
	delete(s.rep_buf)
	delete(s.idx_buf)
	delete(s.i64_buf)
	delete(s.tmp_buf)
	delete(s.pred_page_nodes)
	delete(s.dict_nodes)
	delete(s.dict_pass)
	delete(s.pass_scratch)
	zstd.decoder_destroy(&s.zdec)
}

// Runs `run_rg(ctx, idx, &ps, rg_alloc, w_alloc)` across `0 ..< count` RowGroups, reusing one `Parquet_Page_Scratch`
// and an optional per-worker `mem.Dynamic_Arena` across all RowGroups claimed by each worker.
@(private)
fan_rg_workers :: #force_inline proc(
	runner: ^tape.Runner,
	count: int,
	budget: tape.Budget,
	allocator: runtime.Allocator,
	ctx: ^$C,
	$run_rg: proc(c: ^C, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc, w_alloc: runtime.Allocator),
) {
	if count <= 0 {
		return
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)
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
			run_rg(w.ctx, idx, &ps, rg_alloc, w.w_alloc)
			reset_parquet_page_scratch(&ps)
			if w.use_arena {
				build.worker_arena_reset(&arena)
			}
		}
	}
	build.fan_workers(runner, count, &wrap, worker)
}

@(private, require_results)
try_charge_shared_mem :: proc "contextless" (shared: ^u64, add, limit: u64) -> (remaining: u64, ok: bool) {
	if limit == 0 {
		return max(u64), true
	}
	cur := intrinsics.atomic_load_explicit(shared, .Relaxed)
	for {
		if add > limit || cur > limit - add {
			return 0, false
		}
		next := cur + add
		prev, swapped := intrinsics.atomic_compare_exchange_weak_explicit(shared, cur, next, .Relaxed, .Relaxed)
		if swapped {
			return limit - next, true
		}
		cur = prev
	}
}

@(private, require_results)
check_flat_chunk_num_values :: #force_inline proc "contextless" (cc: ^Column_Chunk, rg_rows: int) -> tape.Error {
	if !cc.has_meta || cc.meta_data.num_values != i64(rg_rows) {
		return fault_at(u64(max(cc.file_offset, 0)), .Bad_Page)
	}
	return nil
}

@(private, require_results)
alloc_flat_build_buffers :: proc(
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	allocator: runtime.Allocator,
) -> (nodes: []tape.Node, counts: []tape.Child_Count, nrows, need_counts: int, mem_cap: u64, err: tape.Error) {
	ncols := len(tree.leaves)
	mem_cap = tape.effective_decomp_limit(opts.budget)
	nodes, nrows, need_counts = build.alloc_flat_table_nodes(meta.num_rows, ncols, opts.budget, mem_cap, allocator) or_return
	defer if err != nil { free(raw_data(nodes), allocator) }
	cerr: runtime.Allocator_Error
	counts, cerr = tape.alloc_flat_counts(nrows, ncols, allocator)
	if cerr != nil { return nil, nil, 0, 0, 0, cerr }
	return nodes, counts, nrows, need_counts, mem_cap, nil
}

@(private)
init_flat_key_nodes :: proc "contextless" (cols: []Schema_Element, dst: []u8, key_nodes: []tape.Node, schema_tolerated: bool) -> (off: u64) {
	for &se, ci in cols {
		copy(dst[off:], se.name)
		key_nodes[ci] = {
			lo       = off,
			n        = u32(len(se.name)),
			kind     = .String,
			role     = .Key,
			spelling = key_spelling_for(schema_elem_invalid_utf8(se.name, schema_tolerated)),
		}
		off += u64(len(se.name))
	}
	return off
}

@(private, require_results)
finish_flat_doc :: proc(
	owned_src: []u8,
	nodes: []tape.Node,
	counts: []tape.Child_Count,
	key_nodes: []tape.Node,
	f: ^tape.Format,
	tree: ^Schema_Tree,
	opts: Options,
	nrows: int,
	tolerated, saw_date: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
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
	has_dates := tree_has_dates(tree)
	dups_may_drop := has_dates && saw_date && (opts.dups == .First || opts.dups == .Last || (opts.dups == .Default && f.dups != .All)) &&
		ext != nil && len(ext.format.(tape.Tabular_Ext).tables) > 0 && !bool(ext.format.(tape.Tabular_Ext).tables[0].unique_keys)
	if dups_may_drop {
		doc.flags += {.Dates}
		ncols := len(tree.leaves)
		kept_first := opts.dups == .First || (opts.dups == .Default && f.dups == .First)
		visible_date := false
		for &lf, ci in tree.leaves {
			if !is_dated_col(lf.elem) { continue }
			shadowed := false
			for oj in 0 ..< ncols {
				if oj == ci || (kept_first && oj > ci) || (!kept_first && oj < ci) { continue }
				if tape.lax_same_text(owned_src, key_nodes[oj], owned_src, key_nodes[ci]) { shadowed = true; break }
			}
			if shadowed { continue }
			for r in 0 ..< nrows {
				nd := nodes[1 + r * (1 + ncols) + 1 + ci]
				if nd.kind == .String && nd.spelling & tape.TEXT_STYLE == tape.STYLE_DATED {
					visible_date = true
					break
				}
			}
			if visible_date { break }
		}
		if visible_date { doc.present += {.Tag} }
	} else {
		mark_parquet_dates(&doc, has_dates, saw_date)
	}
	return doc, nil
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
	vctx := Val_Flat_Ctx{
		src      = src,
		meta     = meta,
		tree     = tree,
		errs     = errs,
		budget   = opts.budget,
		lax_utf8 = lax_utf8,
	}

	run_rg :: proc(c: ^Val_Flat_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc, _: runtime.Allocator) {
		rg := &c.meta.row_groups[idx]
		nrows := int(rg.num_rows)
		tol := false
		steps := u64(0)
		for &lf, ci in c.tree.leaves {
			cc := &rg.columns[ci]
			if verr := check_flat_chunk_num_values(cc, nrows); verr != nil {
				c.errs[idx] = verr
				return
			}
			clear(&ps.slab)
			if derr := decode_chunk_pages(
				c.src, lf.elem, cc, lf.max_def, lf.max_rep, nrows,
				&ps.slab, nil, nil, nil, c.lax_utf8, &tol, c.budget, &steps, ps, rg_alloc,
			); derr != nil {
				c.errs[idx] = derr
				return
			}
		}
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, &vctx, run_rg)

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
	cols := meta.schema[1:]
	ncols := len(tree.leaves)
	nodes, counts, nrows, need_counts, _ := alloc_flat_build_buffers(meta, tree, opts, allocator) or_return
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

	nrg := len(meta.row_groups)
	row_starts, rserr := make([]int, nrg, allocator)
	if rserr != nil { return {}, rserr }
	defer delete(row_starts, allocator)
	acc := 0
	for &rg, rgi in meta.row_groups {
		row_starts[rgi] = acc
		acc += int(rg.num_rows)
	}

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
		src:             []u8,
		meta:            ^File_Meta_Data,
		tree:            ^Schema_Tree,
		row_starts:      []int,
		nodes:           []tape.Node,
		results:         []RG_Result,
		budget:          tape.Budget,
		shared_mem:      u64,
		shared_exceeded: bool,
		lax_utf8:        bool,
	}
	pctx := Par_Ctx{
		src        = src,
		meta       = meta,
		tree       = tree,
		row_starts = row_starts,
		nodes      = nodes,
		results    = results,
		budget     = opts.budget,
		shared_mem = fixed_bytes + names_bytes,
		lax_utf8   = .Invalid_Utf8 in opts.tolerate,
	}

	run_rg :: proc(c: ^Par_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc, w_alloc: runtime.Allocator) {
		res := &c.results[idx]
		if intrinsics.atomic_load_explicit(&c.shared_exceeded, .Relaxed) {
			res.err = tape.Exceeded{at = 0, kind = .Memory}
			return
		}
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
		charged := u64(0)
		for &lf, ci in c.tree.leaves {
			cc := &rg.columns[ci]
			if verr := check_flat_chunk_num_values(cc, rg_rows); verr != nil {
				res.err = verr
				return
			}
			rg_budget := c.budget
			if c.budget.memory > 0 {
				cur := intrinsics.atomic_load_explicit(&c.shared_mem, .Relaxed)
				if cur > c.budget.memory {
					intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
					res.err = tape.Exceeded{at = 0, kind = .Memory}
					return
				}
				rg_budget.memory = charged + (c.budget.memory - cur)
			}
			if derr := decode_chunk_pages(
				c.src, lf.elem, cc, lf.max_def, lf.max_rep, rg_rows,
				&ps.slab, col_tmp, nil, nil, c.lax_utf8, &tol, rg_budget, &steps, ps, rg_alloc, &saw_date,
			); derr != nil {
				if ex, is_ex := derr.(tape.Exceeded); is_ex && ex.kind == .Memory {
					intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				}
				res.err = derr
				return
			}
			if c.budget.memory > 0 && u64(len(ps.slab)) > charged {
				delta := u64(len(ps.slab)) - charged
				if _, ok := try_charge_shared_mem(&c.shared_mem, delta, c.budget.memory); !ok {
					intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
					res.err = tape.Exceeded{at = 0, kind = .Memory}
					return
				}
				charged += delta
			}
			#no_bounds_check for r in 0 ..< rg_rows {
				c.nodes[1 + (row_base + r) * stride + 1 + ci] = col_tmp[r]
			}
		}
		res.tolerated = tol
		res.saw_date = saw_date
		if len(ps.slab) > 0 {
			res.slab = ps.slab[:]
			ps.slab = {}
			ps.slab.allocator = w_alloc
		}
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, &pctx, run_rg)

	tolerated := schema_tolerated
	saw_date := false
	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		tolerated ||= rr.tolerated
		saw_date ||= rr.saw_date
	}

	total_slab := names_bytes
	for &rr in results {
		total_slab += u64(len(rr.slab))
	}
	if total_slab > u64(max(int)) || (opts.budget.memory > 0 && total_slab > opts.budget.memory - fixed_bytes) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}

	key_nodes, knerr := make([]tape.Node, ncols, allocator)
	if knerr != nil { return {}, knerr }
	defer delete(key_nodes, allocator)

	merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if merr != nil { return {}, merr }
	defer if err != nil { free(raw_data(merged), allocator) }

	off := init_flat_key_nodes(cols, merged, key_nodes, schema_tolerated)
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
	return finish_flat_doc(merged[:int(total_slab)], nodes, counts, key_nodes, f, tree, opts, nrows, tolerated, saw_date, allocator)
}
