package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Flat-table scan execution helpers: serial & parallel RowGroup decoding, row-level predicate
// filtering, full-document assembly, and `build.query` fallback over pruned columns.

@(private = "file", require_results)
filter_rg_rows :: proc(
	drg: ^Decoded_RG,
	slab: []u8,
	plan: Demand_Plan,
	filter: ^Stat_Filter,
	pred_cols: []int,
	allocator: runtime.Allocator,
) -> runtime.Allocator_Error {
	r_lo := int(max(plan.row_lo - drg.start, 0))
	r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
	if filter == nil || !filter.filter_rows || len(filter.preds) == 0 {
		drg.kept_n = max(r_hi - r_lo, 0)
		return nil
	}
	rmask := make([]bool, drg.num_rows, allocator) or_return
	drg.row_mask = rmask
	kept := 0
	for r := r_lo; r < r_hi; r += 1 {
		match := true
		for pred, pi in filter.preds {
			pci := pred_cols[pi]
			if pci < 0 || drg.cols[pci] == nil {
				if pred.op != .Is_Null { match = false; break }
				continue
			}
			if !tape.col_cell_matches_pred(slab, drg.cols[pci][r], pred, number_value) {
				match = false
				break
			}
		}
		if match {
			rmask[r] = true
			kept += 1
		}
	}
	drg.kept_n = kept
	return nil
}

@(private, require_results)
decode_scan_rgs_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	cols: []Schema_Element,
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
	Par_RG_Out :: struct {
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

	scan_worker :: proc(raw_ctx: rawptr, slot: int) {
		c := (^Scan_Par_Ctx)(raw_ctx)
		po := &c.outs[slot]
		rgi := c.sel_rgs[slot]
		rg := &c.meta.row_groups[rgi]
		ncols := len(c.cols)
		rg_rows := int(rg.num_rows)
		po.stats.rows_scanned = rg.num_rows

		col_slices, cserr := make([][]tape.Node, ncols, c.allocator)
		if cserr != nil { po.err = cserr; return }
		drg := &c.decoded_rgs[slot]
		drg^ = {rgi = rgi, start = c.rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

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

		tol := false
		steps := u64(0)
		mem_limit := effective_decomp_limit(c.budget)
		for &lf, ci in c.tree.leaves {
			if !c.decode_cols[ci] { continue }
			if u64(rg_rows) > mem_limit / size_of(tape.Node) {
				po.err = tape.Exceeded{at = 0, kind = .Memory}
				return
			}
			cnodes, cnerr := make([]tape.Node, rg_rows, c.allocator)
			if cnerr != nil { po.err = cnerr; return }
			drg.cols[ci] = cnodes
			if derr := decode_chunk_pages(
				c.src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				rg_rows,
				&slab,
				cnodes,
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
				&po.stats,
				c.allocator,
				&zdec,
				&drg.saw_date,
			); derr != nil {
				po.err = derr
				return
			}
		}

		if ferr := filter_rg_rows(drg, slab[:], c.plan, c.filter, c.pred_cols, c.allocator); ferr != nil {
			po.err = ferr
			return
		}

		po.tolerated = tol
		if len(slab) > 0 {
			exact, eerr := tape.alloc_exact(len(slab), 8, c.allocator)
			if eerr != nil { po.err = eerr; return }
			copy(exact, slab[:])
			po.slab = exact[:len(slab)]
		}
	}

	tape.fan_each(runner, rgs_read, scan_worker, &sctx)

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

		for &lf, ci in tree.leaves {
			if !decode_cols[ci] { continue }
			if u64(rg_rows) > mem_limit / size_of(tape.Node) {
				return nil, 0, tape.Exceeded{at = 0, kind = .Memory}
			}
			cnodes, cne := make([]tape.Node, rg_rows, allocator)
			if cne != nil { return nil, 0, cne }
			drg.cols[ci] = cnodes
			decode_chunk_pages(
				src,
				lf.elem,
				&rg.columns[ci],
				lf.max_def,
				lf.max_rep,
				rg_rows,
				&slab,
				cnodes,
				nil,
				nil,
				lax_utf8,
				tolerated,
				budget,
				&steps,
				&decomp_buf,
				&def_buf,
				&rep_buf,
				&idx_buf,
				stats,
				allocator,
				&zdec,
				&drg.saw_date,
			) or_return
			if u64(len(slab)) > mem_limit - total_cnodes_bytes {
				return nil, 0, tape.Exceeded{at = 0, kind = .Memory}
			}
		}

		if ferr := filter_rg_rows(drg, slab[:], plan, filter, pred_cols, allocator); ferr != nil {
			return nil, 0, ferr
		}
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
