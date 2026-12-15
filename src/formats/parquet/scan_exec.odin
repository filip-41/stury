package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Flat-table scan execution helpers: serial & parallel RowGroup decoding, row-level predicate
// filtering, full-document assembly, and `build.query` fallback over pruned columns.

@(private = "file", require_results)
scan_decode_col :: proc(
	src: []u8,
	rg: ^Row_Group,
	lf: ^Leaf_Info,
	ci, rg_rows: int,
	materialize: bool,
	col_preds: []tape.Col_Pred,
	rmask: []bool,
	rmask_active, skip_masked_nodes, lax_utf8: bool,
	drg: ^Decoded_RG,
	slab: ^[dynamic]u8,
	decomp_buf: ^[dynamic]u8,
	def_buf, rep_buf, idx_buf: ^[dynamic]u32,
	stats: ^Scan_Stats,
	zdec: ^zstd.Decoder,
	steps: ^u64,
	tolerated: ^bool,
	mem_limit, slab_limit: u64,
	budget: tape.Budget,
	node_alloc, scratch_alloc: runtime.Allocator,
) -> tape.Error {
	cnodes: []tape.Node
	if materialize {
		if u64(rg_rows) > mem_limit / size_of(tape.Node) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		cn, cne := make([]tape.Node, rg_rows, node_alloc)
		if cne != nil { return cne }
		cnodes = cn
		drg.cols[ci] = cn
	}
	decode_chunk_pages(
		src,
		lf.elem,
		&rg.columns[ci],
		lf.max_def,
		lf.max_rep,
		rg_rows,
		slab,
		cnodes,
		nil,
		nil,
		lax_utf8,
		tolerated,
		budget,
		steps,
		decomp_buf,
		def_buf,
		rep_buf,
		idx_buf,
		stats,
		scratch_alloc,
		zdec,
		&drg.saw_date,
		col_preds,
		rmask,
		rmask_active,
		skip_masked_nodes,
	) or_return
	if slab_limit > 0 && u64(len(slab^)) > slab_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	return nil
}

@(private = "file", require_results)
decode_and_filter_rg :: proc(
	src: []u8,
	rg: ^Row_Group,
	tree: ^Schema_Tree,
	keep_cols, decode_cols: []bool,
	plan: Demand_Plan,
	filter: ^Stat_Filter,
	pred_cols: []int,
	drg: ^Decoded_RG,
	slab: ^[dynamic]u8,
	decomp_buf: ^[dynamic]u8,
	def_buf, rep_buf, idx_buf: ^[dynamic]u32,
	stats: ^Scan_Stats,
	zdec: ^zstd.Decoder,
	steps: ^u64,
	lax_utf8: bool,
	tolerated: ^bool,
	mem_limit, slab_limit: u64,
	budget: tape.Budget,
	node_alloc, scratch_alloc: runtime.Allocator,
) -> tape.Error {
	rg_rows := drg.num_rows
	r_lo := int(max(plan.row_lo - drg.start, 0))
	r_hi := int(min(plan.row_hi - drg.start, i64(rg_rows)))
	has_filter := filter != nil && filter.filter_rows && len(filter.preds) > 0
	if !has_filter {
		for &lf, ci in tree.leaves {
			if !decode_cols[ci] { continue }
			scan_decode_col(
				src, rg, &lf, ci, rg_rows, true, nil, nil, false, false, lax_utf8,
				drg, slab, decomp_buf, def_buf, rep_buf, idx_buf, stats, zdec, steps,
				tolerated, mem_limit, slab_limit, budget, node_alloc, scratch_alloc,
			) or_return
		}
		drg.kept_n = max(r_hi - r_lo, 0)
		return nil
	}

	if rg_rows < 0 || u64(rg_rows) > mem_limit {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	rmask, rerr := make([]bool, rg_rows, node_alloc)
	if rerr != nil { return rerr }
	drg.row_mask = rmask
	if r_hi <= r_lo {
		drg.kept_n = 0
		return nil
	}
	for pred, pi in filter.preds {
		pci := pred_cols[pi]
		if pci < 0 && pred.op != .Is_Null {
			drg.kept_n = 0
			return nil
		}
	}

	ncols := len(tree.leaves)
	eval_done, ederr := make([]bool, ncols, scratch_alloc)
	if ederr != nil { return ederr }
	defer delete(eval_done, scratch_alloc)
	col_preds := make([dynamic]tape.Col_Pred, scratch_alloc)
	defer delete(col_preds)

	rmask_active := false
	surv := r_hi - r_lo
	for pi in 0 ..< len(filter.preds) {
		ci := pred_cols[pi]
		if ci < 0 || !decode_cols[ci] || eval_done[ci] { continue }
		eval_done[ci] = true
		clear(&col_preds)
		for pj in pi ..< len(filter.preds) {
			if pred_cols[pj] == ci {
				if _, aerr := append(&col_preds, filter.preds[pj]); aerr != nil { return aerr }
			}
		}
		scan_decode_col(
			src, rg, &tree.leaves[ci], ci, rg_rows, keep_cols[ci], col_preds[:], rmask, rmask_active, true, lax_utf8,
			drg, slab, decomp_buf, def_buf, rep_buf, idx_buf, stats, zdec, steps,
			tolerated, mem_limit, slab_limit, budget, node_alloc, scratch_alloc,
		) or_return
		rmask_active = true
		surv = 0
		#no_bounds_check for r in r_lo ..< r_hi {
			if rmask[r] { surv += 1 }
		}
		if surv == 0 {
			drg.kept_n = 0
			return nil
		}
	}

	if !rmask_active {
		for r in r_lo ..< r_hi { rmask[r] = true }
		surv = r_hi - r_lo
	} else {
		for r in 0 ..< r_lo { rmask[r] = false }
		for r in r_hi ..< rg_rows { rmask[r] = false }
	}

	for &lf, ci in tree.leaves {
		if !decode_cols[ci] || eval_done[ci] { continue }
		scan_decode_col(
			src, rg, &lf, ci, rg_rows, true, nil, nil, false, false, lax_utf8,
			drg, slab, decomp_buf, def_buf, rep_buf, idx_buf, stats, zdec, steps,
			tolerated, mem_limit, slab_limit, budget, node_alloc, scratch_alloc,
		) or_return
	}
	drg.kept_n = surv
	return nil
}

@(private, require_results)
decode_scan_rgs_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	cols: []Schema_Element,
	keep_cols: []bool,
	decode_cols: []bool,
	sel_rgs: []int,
	rg_starts: []i64,
	plan: Demand_Plan,
	filter: ^Stat_Filter,
	pred_cols: []int,
	decoded_rgs: []Decoded_RG,
	key_nodes: []tape.Node,
	budget: tape.Budget,
	mem_limit, total_cnodes_bytes: u64,
	lax_utf8: bool,
	tolerated: ^bool,
	stats: ^Scan_Stats,
	runner: ^tape.Runner,
	allocator: runtime.Allocator,
) -> (owned_src: []u8, total_surviving_rows: int, err: tape.Error) {
	rgs_read := len(sel_rgs)
	Par_RG_Out :: struct #align(tape.CACHE_LINE) {
		slab:      []u8,
		stats:     Scan_Stats,
		tolerated: bool,
		err:       tape.Error,
	}
	par_outs, poerr := make([]Par_RG_Out, rgs_read, allocator)
	if poerr != nil { return nil, 0, poerr }
	defer {
		for &po in par_outs {
			if raw_data(po.slab) != nil { free(raw_data(po.slab), allocator) }
		}
		delete(par_outs, allocator)
	}

	Scan_Par_Ctx :: struct {
		src:         []u8,
		meta:        ^File_Meta_Data,
		tree:        ^Schema_Tree,
		cols:        []Schema_Element,
		keep_cols:   []bool,
		decode_cols: []bool,
		sel_rgs:     []int,
		rg_starts:   []i64,
		plan:        Demand_Plan,
		filter:      ^Stat_Filter,
		pred_cols:   []int,
		decoded_rgs: []Decoded_RG,
		outs:        []Par_RG_Out,
		budget:      tape.Budget,
		lax_utf8:    bool,
		allocator:   runtime.Allocator,
	}
	locked: hook.Locked_Allocator
	hook.locked_allocator_init(&locked, allocator)
	w_alloc := hook.locked_allocator(&locked)

	sctx := Scan_Par_Ctx{
		src         = src,
		meta        = meta,
		tree        = tree,
		cols        = cols,
		keep_cols   = keep_cols,
		decode_cols = decode_cols,
		sel_rgs     = sel_rgs,
		rg_starts   = rg_starts,
		plan        = plan,
		filter      = filter,
		pred_cols   = pred_cols,
		decoded_rgs = decoded_rgs,
		outs        = par_outs,
		budget      = budget,
		lax_utf8    = lax_utf8,
		allocator   = w_alloc,
	}

	run_rg :: proc(c: ^Scan_Par_Ctx, slot: int, ps: ^Parquet_Page_Scratch, rg_alloc: runtime.Allocator) {
		po := &c.outs[slot]
		rgi := c.sel_rgs[slot]
		rg := &c.meta.row_groups[rgi]
		ncols := len(c.cols)
		rg_rows := int(rg.num_rows)
		po.stats.rows_scanned = rg.num_rows

		col_slices, cserr := make([][]tape.Node, ncols, c.allocator)
		if cserr != nil {
			po.err = cserr
			return
		}
		drg := &c.decoded_rgs[slot]
		drg^ = {rgi = rgi, start = c.rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

		tol := false
		steps := u64(0)
		rg_mem_limit := effective_decomp_limit(c.budget)
		if derr := decode_and_filter_rg(
			c.src,
			rg,
			c.tree,
			c.keep_cols,
			c.decode_cols,
			c.plan,
			c.filter,
			c.pred_cols,
			drg,
			&ps.slab,
			&ps.decomp_buf,
			&ps.def_buf,
			&ps.rep_buf,
			&ps.idx_buf,
			&po.stats,
			&ps.zdec,
			&steps,
			c.lax_utf8,
			&tol,
			rg_mem_limit,
			0,
			c.budget,
			c.allocator,
			rg_alloc,
		); derr != nil {
			po.err = derr
			return
		}
		po.tolerated = tol
		if len(ps.slab) > 0 {
			exact, eerr := tape.alloc_exact(len(ps.slab), 8, c.allocator)
			if eerr != nil {
				po.err = eerr
				return
			}
			copy(exact, ps.slab[:])
			po.slab = exact[:len(ps.slab)]
		}
	}

	fan_rg_workers(runner, rgs_read, budget, allocator, w_alloc, &sctx, run_rg)

	total_slab := u64(0)
	for &se in cols { total_slab += u64(len(se.name)) }
	for &po, slot in par_outs {
		if po.err != nil { return nil, 0, po.err }
		tolerated^ ||= po.tolerated
		total_slab += u64(len(po.slab))
		total_surviving_rows += decoded_rgs[slot].kept_n
		if stats != nil {
			stats.rows_scanned += po.stats.rows_scanned
			stats.compressed_bytes_read += po.stats.compressed_bytes_read
			stats.uncompressed_bytes_decoded += po.stats.uncompressed_bytes_decoded
		}
	}
	if total_slab > u64(max(int)) || total_slab > mem_limit - total_cnodes_bytes {
		return nil, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if merr != nil { return nil, 0, merr }
	off := u64(0)
	for &se, ci in cols {
		copy(merged[off:], se.name)
		key_nodes[ci] = {lo = off, n = u32(len(se.name)), kind = .String, role = .Key, spelling = key_spelling_for(se.name_invalid_utf8)}
		off += u64(len(se.name))
	}
	for &po, slot in par_outs {
		base := off
		if len(po.slab) > 0 {
			copy(merged[off:], po.slab)
			off += u64(len(po.slab))
		}
		for col in decoded_rgs[slot].cols {
			if col == nil { continue }
			#no_bounds_check for &n in col {
				if n.kind == .String || n.kind == .Bytes || n.kind == .Number {
					n.lo += base
				}
			}
		}
	}
	return merged[:int(total_slab)], total_surviving_rows, nil
}

@(private, require_results)
decode_scan_rgs_serial :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	cols: []Schema_Element,
	keep_cols: []bool,
	decode_cols: []bool,
	sel_rgs: []int,
	rg_starts: []i64,
	plan: Demand_Plan,
	filter: ^Stat_Filter,
	pred_cols: []int,
	decoded_rgs: []Decoded_RG,
	key_nodes: []tape.Node,
	budget: tape.Budget,
	mem_limit, total_cnodes_bytes: u64,
	lax_utf8: bool,
	tolerated: ^bool,
	stats: ^Scan_Stats,
	allocator: runtime.Allocator,
) -> (owned_src: []u8, total_surviving_rows: int, err: tape.Error) {
	ncols := len(cols)
	slab_hint := u64(0)
	for &se in cols { slab_hint += u64(len(se.name)) }
	for rgi in sel_rgs {
		rg := &meta.row_groups[rgi]
		for &cc, ci in rg.columns {
			if ci < len(decode_cols) && decode_cols[ci] && cc.has_meta && cc.meta_data.total_uncompressed_size > 0 {
				slab_hint += u64(cc.meta_data.total_uncompressed_size)
			}
		}
	}
	src_cap := u64(len(src)) * 8 if u64(len(src)) <= max(u64) / 8 else max(u64)
	if slab_hint > src_cap { slab_hint = src_cap }
	if slab_hint > mem_limit { slab_hint = mem_limit }
	if slab_hint > 32 << 20 { slab_hint = 32 << 20 }
	if slab_hint > u64(max(int)) { slab_hint = 0 }
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	if slab_hint > 0 {
		non_zero_reserve(&slab, int(slab_hint)) or_return
	}
	for &se, ci in cols {
		lo := slab_append_checked(&slab, transmute([]u8)se.name, budget, 0) or_return
		key_nodes[ci] = {lo = lo, n = u32(len(se.name)), kind = .String, role = .Key, spelling = key_spelling_for(se.name_invalid_utf8)}
	}

	decomp_buf := make([dynamic]u8, allocator)
	defer delete(decomp_buf)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)
	rep_buf := make([dynamic]u32, allocator)
	defer delete(rep_buf)
	idx_buf := make([dynamic]u32, allocator)
	defer delete(idx_buf)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)
	steps := u64(0)

	for rgi, slot in sel_rgs {
		rg := &meta.row_groups[rgi]
		rg_rows := int(rg.num_rows)
		if stats != nil {
			stats.rows_scanned += rg.num_rows
		}
		col_slices, cserr := make([][]tape.Node, ncols, allocator)
		if cserr != nil { return nil, 0, cserr }
		drg := &decoded_rgs[slot]
		drg^ = {rgi = rgi, start = rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

		decode_and_filter_rg(
			src,
			rg,
			tree,
			keep_cols,
			decode_cols,
			plan,
			filter,
			pred_cols,
			drg,
			&slab,
			&decomp_buf,
			&def_buf,
			&rep_buf,
			&idx_buf,
			stats,
			&zdec,
			&steps,
			lax_utf8,
			tolerated,
			mem_limit,
			mem_limit - total_cnodes_bytes,
			budget,
			allocator,
			allocator,
		) or_return
		total_surviving_rows += drg.kept_n
	}

	owned_src = slab[:]
	slab = {} // ownership transferred to caller
	return owned_src, total_surviving_rows, nil
}

@(private, require_results)
build_scan_full_doc :: proc(
	owned_src: []u8,
	f: ^tape.Format,
	cols: []Schema_Element,
	key_nodes: []tape.Node,
	decoded_rgs: []Decoded_RG,
	total_surviving_rows: int,
	plan: Demand_Plan,
	opts: Options,
	tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ncols := len(cols)
	if u64(total_surviving_rows) > max(u64) / u64(1 + ncols) - 1 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64 := 1 + u64(total_surviving_rows) * u64(1 + ncols)
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && u64(len(owned_src)) + total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_nodes := int(total_nodes_u64)
	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	counts, cerr := tape.alloc_flat_counts(total_surviving_rows, ncols, allocator)
	if cerr != nil { return {}, cerr }
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = u16(min(total_surviving_rows, int(tape.MAX_CHILDREN)))}
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN)))
	w := 1
	#no_bounds_check for &drg in decoded_rgs {
		r_lo := int(max(plan.row_lo - drg.start, 0))
		r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
		for r := r_lo; r < r_hi; r += 1 {
			if drg.row_mask != nil && !drg.row_mask[r] { continue }
			nodes[w] = {n = u32(1 + ncols), kind = .Object, role = .Value, spelling = row_sp}
			w += 1
			for ci in 0 ..< ncols {
				nodes[w] = drg.cols[ci][r]
				w += 1
			}
		}
	}
	ext, eerr := tape.make_tabular_ext(owned_src, key_nodes, opts.dups, total_surviving_rows, allocator, seed = opts.seed)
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
	saw_date, scan_dates := decoded_rgs_date_state(decoded_rgs, false)
	mark_parquet_dates(&doc, cols_has_dates(cols), saw_date, scan_dates)
	return doc, nil
}

@(private)
decoded_rgs_date_state :: proc "contextless" (decoded_rgs: []Decoded_RG, pruned: bool) -> (exact_saw, scan_needed: bool) {
	any_saw := false
	filtered := pruned
	for &drg in decoded_rgs {
		if drg.saw_date { any_saw = true }
		if drg.row_mask != nil || drg.kept_n < drg.num_rows { filtered = true }
	}
	if !any_saw { return false, false }
	return !filtered, filtered
}

@(private, require_results)
build_scan_fallback_doc :: proc(
	owned_src: ^[]u8,
	f: ^tape.Format,
	cols: []Schema_Element,
	keep_cols: []bool,
	key_nodes: []tape.Node,
	decoded_rgs: []Decoded_RG,
	total_surviving_rows: int,
	demand: ^tape.Demand,
	plan: Demand_Plan,
	dups: tape.Duplicates,
	opts: Options,
	tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	ncols := len(cols)
	kept_list := make([dynamic]int, allocator)
	defer delete(kept_list)
	for k, ci in keep_cols {
		if k { append(&kept_list, ci) or_return }
	}
	klen := len(kept_list)
	row_stride := u64(1 + 2 * klen)
	if u64(total_surviving_rows) > max(u64) / row_stride - 1 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	tmp_nodes_u64 := 1 + u64(total_surviving_rows) * row_stride
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if tmp_nodes_u64 > max_nodes || tmp_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && u64(len(owned_src^)) + tmp_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	tmp_nodes_n := int(tmp_nodes_u64)
	tmp_raw, tnerr := tape.alloc_exact(tmp_nodes_n * size_of(tape.Node), align_of(tape.Node), allocator)
	if tnerr != nil { return {}, tnerr }
	tmp_nodes := ([^]tape.Node)(raw_data(tmp_raw))[:tmp_nodes_n]
	tmp_nodes[0] = {n = u32(tmp_nodes_n), kind = .Array, role = .Value, spelling = u16(min(total_surviving_rows, int(tape.MAX_CHILDREN)))}
	tmp_counts_dyn := make([dynamic]tape.Child_Count, allocator)
	defer delete(tmp_counts_dyn)
	if total_surviving_rows >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&tmp_counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(total_surviving_rows)}); aerr != nil {
			free(raw_data(tmp_nodes), allocator)
			return {}, aerr
		}
	}
	w := 1
	rows_pruned := klen < ncols
	for &drg in decoded_rgs {
		r_lo := int(max(plan.row_lo - drg.start, 0))
		r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
		for r := r_lo; r < r_hi; r += 1 {
			if drg.row_mask != nil && !drg.row_mask[r] { continue }
			if klen >= int(tape.MAX_CHILDREN) {
				if _, aerr := append(&tmp_counts_dyn, tape.Child_Count{node = tape.Node_Index(w), count = u32(klen)}); aerr != nil {
					free(raw_data(tmp_nodes), allocator)
					return {}, aerr
				}
			}
			tmp_nodes[w] = {n = u32(1 + 2 * klen), kind = .Object, role = .Value, spelling = u16(min(klen, int(tape.MAX_CHILDREN)))}
			w += 1
			for ci in kept_list {
				tmp_nodes[w] = key_nodes[ci]
				w += 1
				tmp_nodes[w] = drg.cols[ci][r]
				w += 1
			}
		}
	}
	tmp_counts: []tape.Child_Count
	if len(tmp_counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(tmp_counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			free(raw_data(tmp_nodes), allocator)
			return {}, cerr
		}
		tmp_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(tmp_counts_dyn)]
		copy(tmp_counts, tmp_counts_dyn[:])
	}
	tmp_doc := tape.Document{
		src        = owned_src^,
		nodes      = tmp_nodes,
		format     = f,
		flags      = {.Owns_Src} + ({.Tolerated} if tolerated else {}),
		counts     = tmp_counts,
		root_close = u64(len(owned_src^)),
		allocator  = allocator,
	}
	owned_src^ = nil // ownership transferred to `tmp_doc`
	if derr := build.builder_dups(&tmp_doc, opts.dups, nil, opts.seed); derr != nil {
		return {}, derr
	}
	saw_date, scan_dates := decoded_rgs_date_state(decoded_rgs, rows_pruned)
	mark_parquet_dates(&tmp_doc, cols_has_dates(cols), saw_date, scan_dates)
	qdoc, qerr := build.query({doc = &tmp_doc}, demand, opts, allocator)
	if qerr != nil {
		tape.destroy(&tmp_doc)
		return {}, qerr
	}
	if rows_pruned {
		missing_names := make([dynamic]string, allocator)
		defer delete(missing_names)
		collect_missing_top_names_flat(demand, cols, &missing_names) or_return
		if perr := attach_pruned_partial(&tmp_doc, &qdoc, ncols, total_surviving_rows, missing_names[:], dups, allocator); perr != nil {
			tape.destroy(&qdoc)
			tape.destroy(&tmp_doc)
			return {}, perr
		}
	} else {
		tmp_doc.partial = qdoc.partial
		qdoc.partial = nil
	}
	tape.destroy(&qdoc)
	return tmp_doc, nil
}

@(private = "file", require_results)
collect_missing_top_names_flat :: proc(demand: ^tape.Demand, cols: []Schema_Element, missing_names: ^[dynamic]string) -> runtime.Allocator_Error {
	if len(demand.nodes) == 0 { return nil }
	droot := &demand.nodes[0]
	for ei in droot.edges ..< droot.edges + droot.n_edges {
		rn := &demand.nodes[demand.edges[ei].to]
		if rn.n_ends > 0 || rn.descend != 0 { continue }
		for cei in rn.edges ..< rn.edges + rn.n_edges {
			name, is_name := demand.edges[cei].step.(tape.Name)
			if !is_name { continue }
			s := string(name)
			matched := false
			for &se in cols {
				if name_equals(se.name, se.name_invalid_utf8, s) {
					matched = true
					break
				}
			}
			if matched { continue }
			dup := false
			for existing in missing_names^ {
				if existing == s { dup = true; break }
			}
			if !dup {
				append(missing_names, s) or_return
			}
		}
	}
	return nil
}
