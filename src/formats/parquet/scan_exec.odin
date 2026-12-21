package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Flat-table scan execution helpers: serial & parallel RowGroup decoding and `build.query` fallback over pruned columns.

@(private)
rg_row_range :: #force_inline proc "contextless" (plan: build.Columnar_Demand_Plan, start: i64, num_rows: int) -> (r_lo, r_hi: int) {
	r_lo = int(max(plan.row_lo - start, 0))
	r_hi = int(min(plan.row_hi - start, i64(num_rows)))
	return
}

@(private = "file", require_results)
decode_scan_rg :: proc(
	src: []u8,
	rg: ^Row_Group,
	tree: ^Schema_Tree,
	keep_cols: []bool,
	plan: build.Columnar_Demand_Plan,
	drg: ^Decoded_RG,
	slab: ^[dynamic]u8,
	sc: ^Parquet_Page_Scratch,
	steps: ^u64,
	lax_utf8: bool,
	tolerated: ^bool,
	mem_limit, slab_limit: u64,
	budget: tape.Budget,
	node_alloc, scratch_alloc: runtime.Allocator,
) -> tape.Error {
	rg_rows := drg.num_rows
	r_lo, r_hi := rg_row_range(plan, drg.start, rg_rows)
	for &lf, ci in tree.leaves {
		if !keep_cols[ci] { continue }
		if u64(rg_rows) > mem_limit / size_of(tape.Node) {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		cn, cne := make([]tape.Node, rg_rows, node_alloc)
		if cne != nil { return cne }
		drg.cols[ci] = cn
		decode_chunk_pages(
			src, lf.elem, &rg.columns[ci], lf.max_def, lf.max_rep, rg_rows,
			slab, cn, nil, nil, lax_utf8, tolerated, budget, steps, sc, scratch_alloc, &drg.saw_date,
		) or_return
		if u64(len(slab^)) > slab_limit {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	drg.kept_n = max(r_hi - r_lo, 0)
	return nil
}

@(private, require_results)
decode_scan_rgs_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	cols: []Schema_Element,
	keep_cols: []bool,
	sel_rgs: []int,
	rg_starts: []i64,
	plan: build.Columnar_Demand_Plan,
	decoded_rgs: []Decoded_RG,
	key_nodes: []tape.Node,
	budget: tape.Budget,
	mem_limit, total_cnodes_bytes: u64,
	lax_utf8: bool,
	schema_tolerated: bool,
	tolerated: ^bool,
	runner: ^tape.Runner,
	allocator: runtime.Allocator,
) -> (owned_src: []u8, total_surviving_rows: int, err: tape.Error) {
	rgs_read := len(sel_rgs)
	Par_RG_Out :: struct #align(tape.CACHE_LINE) {
		slab:      []u8,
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

	names_bytes := u64(0)
	for &se in cols { names_bytes += u64(len(se.name)) }
	if budget.memory > 0 && (total_cnodes_bytes > mem_limit || names_bytes > mem_limit - total_cnodes_bytes) {
		return nil, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	Scan_Par_Ctx :: struct {
		src:             []u8,
		meta:            ^File_Meta_Data,
		tree:            ^Schema_Tree,
		cols:            []Schema_Element,
		keep_cols:       []bool,
		sel_rgs:         []int,
		rg_starts:       []i64,
		plan:            build.Columnar_Demand_Plan,
		decoded_rgs:     []Decoded_RG,
		outs:            []Par_RG_Out,
		budget:          tape.Budget,
		slab_budget:     u64,
		slab_used:       u64,
		shared_exceeded: bool,
		lax_utf8:        bool,
	}
	sctx := Scan_Par_Ctx{
		src         = src,
		meta        = meta,
		tree        = tree,
		cols        = cols,
		keep_cols   = keep_cols,
		sel_rgs     = sel_rgs,
		rg_starts   = rg_starts,
		plan        = plan,
		decoded_rgs = decoded_rgs,
		outs        = par_outs,
		budget      = budget,
		slab_budget = mem_limit - total_cnodes_bytes - names_bytes if budget.memory > 0 else 0,
		lax_utf8    = lax_utf8,
	}

	run_rg :: proc(c: ^Scan_Par_Ctx, slot: int, ps: ^Parquet_Page_Scratch, rg_alloc, w_alloc: runtime.Allocator) {
		po := &c.outs[slot]
		if intrinsics.atomic_load_explicit(&c.shared_exceeded, .Relaxed) {
			po.err = tape.Exceeded{at = 0, kind = .Memory}
			return
		}
		rgi := c.sel_rgs[slot]
		rg := &c.meta.row_groups[rgi]
		ncols := len(c.cols)
		rg_rows := int(rg.num_rows)

		col_slices, cserr := make([][]tape.Node, ncols, w_alloc)
		if cserr != nil {
			po.err = cserr
			return
		}
		drg := &c.decoded_rgs[slot]
		drg^ = {start = c.rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

		tol := false
		steps := u64(0)
		rg_budget := c.budget
		if c.budget.memory > 0 {
			cur := intrinsics.atomic_load_explicit(&c.slab_used, .Relaxed)
			if cur > c.slab_budget {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				po.err = tape.Exceeded{at = 0, kind = .Memory}
				return
			}
			rg_budget.memory = c.slab_budget - cur
		}
		rg_mem_limit := tape.effective_decomp_limit(rg_budget)
		if derr := decode_scan_rg(
			c.src, rg, c.tree, c.keep_cols, c.plan, drg, &ps.slab, ps,
			&steps, c.lax_utf8, &tol, rg_mem_limit, rg_budget.memory if c.budget.memory > 0 else max(u64), rg_budget, w_alloc, rg_alloc,
		); derr != nil {
			if ex, is_ex := derr.(tape.Exceeded); is_ex && ex.kind == .Memory {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
			}
			po.err = derr
			return
		}
		if c.budget.memory > 0 && len(ps.slab) > 0 {
			if _, ok := try_charge_shared_mem(&c.slab_used, u64(len(ps.slab)), c.slab_budget); !ok {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				po.err = tape.Exceeded{at = 0, kind = .Memory}
				return
			}
		}
		po.tolerated = tol
		if len(ps.slab) > 0 {
			po.slab = ps.slab[:]
			ps.slab = {}
			ps.slab.allocator = w_alloc
		}
	}

	fan_rg_workers(runner, rgs_read, budget, allocator, &sctx, run_rg)

	total_slab := u64(0)
	for &se in cols { total_slab += u64(len(se.name)) }
	for &po, slot in par_outs {
		if po.err != nil { return nil, 0, po.err }
		tolerated^ ||= po.tolerated
		total_slab += u64(len(po.slab))
		total_surviving_rows += decoded_rgs[slot].kept_n
	}
	if total_slab > u64(max(int)) || total_slab > mem_limit - total_cnodes_bytes {
		return nil, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	merged, merr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if merr != nil { return nil, 0, merr }
	off := init_flat_key_nodes(cols, merged, key_nodes, schema_tolerated)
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
	sel_rgs: []int,
	rg_starts: []i64,
	plan: build.Columnar_Demand_Plan,
	decoded_rgs: []Decoded_RG,
	key_nodes: []tape.Node,
	budget: tape.Budget,
	mem_limit, total_cnodes_bytes: u64,
	lax_utf8: bool,
	schema_tolerated: bool,
	tolerated: ^bool,
	allocator: runtime.Allocator,
) -> (owned_src: []u8, total_surviving_rows: int, steps_used: u64, err: tape.Error) {
	ncols := len(cols)
	names_bytes := u64(0)
	for &se in cols { names_bytes += u64(len(se.name)) }
	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	reserve_slab_hint(&slab, len(src), mem_limit, total_cnodes_bytes, names_bytes, meta.row_groups, sel_rgs, keep_cols) or_return
	if names_bytes > 0 {
		if budget.memory > 0 && names_bytes > budget.memory {
			return nil, 0, 0, tape.Exceeded{at = 0, kind = .Memory}
		}
		non_zero_resize(&slab, int(names_bytes)) or_return
	}
	_ = init_flat_key_nodes(cols, slab[:], key_nodes, schema_tolerated)
	if u64(len(slab)) > mem_limit - total_cnodes_bytes {
		return nil, 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}

	sc: Parquet_Page_Scratch
	init_parquet_page_scratch(&sc, allocator)
	defer destroy_parquet_page_scratch(&sc)
	steps := u64(0)

	for rgi, slot in sel_rgs {
		rg := &meta.row_groups[rgi]
		rg_rows := int(rg.num_rows)
		col_slices, cserr := make([][]tape.Node, ncols, allocator)
		if cserr != nil { return nil, 0, 0, cserr }
		drg := &decoded_rgs[slot]
		drg^ = {start = rg_starts[rgi], num_rows = rg_rows, cols = col_slices}

		decode_scan_rg(
			src, rg, tree, keep_cols, plan, drg, &slab, &sc,
			&steps, lax_utf8, tolerated, mem_limit, mem_limit - total_cnodes_bytes, budget, allocator, allocator,
		) or_return
		total_surviving_rows += drg.kept_n
	}

	owned_src = slab[:]
	slab = {} // ownership transferred to caller
	return owned_src, total_surviving_rows, steps, nil
}

@(private)
decoded_rgs_date_state :: proc "contextless" (decoded_rgs: []Decoded_RG, pruned: bool) -> (exact_saw, scan_needed: bool) {
	any_saw := false
	filtered := pruned
	for &drg in decoded_rgs {
		if drg.saw_date { any_saw = true }
		if drg.kept_n < drg.num_rows { filtered = true }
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
	plan: build.Columnar_Demand_Plan,
	dups: tape.Duplicates,
	has_dup_cols: bool,
	missing_names: []string,
	steps_used: u64,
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
	_, tmp_nodes_u64 := build.check_flat_nodes(i64(total_surviving_rows), 1 + 2 * u64(klen), opts.budget) or_return
	need_counts := u64(1 if total_surviving_rows >= int(tape.MAX_CHILDREN) else 0) + u64(total_surviving_rows if klen >= int(tape.MAX_CHILDREN) else 0)
	if opts.budget.memory > 0 && u64(len(owned_src^)) + tmp_nodes_u64 * size_of(tape.Node) + need_counts * size_of(tape.Child_Count) > opts.budget.memory {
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
		r_lo, r_hi := rg_row_range(plan, drg.start, drg.num_rows)
		for r := r_lo; r < r_hi; r += 1 {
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
	dups_may_drop := (opts.dups == .First || opts.dups == .Last || (opts.dups == .Default && f.dups != .All)) && has_dup_cols
	saw_date, scan_dates := decoded_rgs_date_state(decoded_rgs, rows_pruned || dups_may_drop)
	mark_parquet_dates(&tmp_doc, cols_has_dates(cols), saw_date, scan_dates)
	q_opts := opts
	if opts.budget.steps > 0 {
		if steps_used >= opts.budget.steps {
			tape.destroy(&tmp_doc)
			return {}, tape.Exceeded{at = 0, kind = .Steps}
		}
		q_opts.budget.steps = opts.budget.steps - steps_used
	}
	qdoc, qerr := build.query({doc = &tmp_doc}, demand, q_opts, allocator)
	if qerr != nil {
		tape.destroy(&tmp_doc)
		return {}, qerr
	}
	if rows_pruned {
		if perr := attach_pruned_partial(&tmp_doc, &qdoc, ncols, missing_names, dups, allocator); perr != nil {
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
