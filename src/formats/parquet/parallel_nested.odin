package parquet

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Multi-threaded nested-schema RowGroup workers for `validate`, `build_nested`, and `scan_nested`
// using `opts.runner` (`build.fan_workers`), per-worker `Dynamic_Arena`, and `Locked_Allocator` inside `fan_rg_workers`.

@(private = "file", require_results)
append_base_slab :: #force_inline proc(slab: ^[dynamic]u8, base_slab: []u8) -> runtime.Allocator_Error {
	if len(base_slab) > 0 {
		if _, aerr := append(slab, ..base_slab); aerr != nil {
			return aerr
		}
	}
	return nil
}

@(private, require_results)
validate_nested_rg_streams :: proc(
	tree: ^Schema_Tree,
	name_spans: []Buf_Span,
	streams: []Leaf_Stream,
	rg_rows: int,
	slab: []u8,
	max_nodes: u64,
	max_depth: u64,
	steps: ^u64,
	step_limit: u64,
	check_map_dups: bool,
	budget: tape.Budget,
	seed: u64,
	nodes_tmp: ^[dynamic]tape.Node,
	counts_tmp: ^[dynamic]tape.Child_Count,
	dup_spill: ^[dynamic]build.Dup_Slot,
	accum_nodes: ^u64 = nil,
) -> tape.Error {
	for _ in 0 ..< rg_rows {
		clear(nodes_tmp)
		clear(counts_tmp)
		row_limit := max_nodes
		if accum_nodes != nil {
			if accum_nodes^ >= max_nodes {
				return tape.Exceeded{at = 0, kind = .Nodes}
			}
			row_limit = max_nodes - accum_nodes^
		}
		emit_nested_row(tree, name_spans, streams, nodes_tmp, counts_tmp, row_limit, max_depth, steps, step_limit, nil, false, budget.memory, u64(len(slab))) or_return
		if accum_nodes != nil {
			accum_nodes^ += u64(len(nodes_tmp^))
		}
		if check_map_dups {
			validate_row_no_dup_keys(slab, nodes_tmp[:], steps, budget, dup_spill, seed) or_return
		}
	}
	return verify_streams_consumed(streams)
}

@(private, require_results)
validate_nested_parallel :: proc(
	src: []u8,
	meta: ^File_Meta_Data,
	tree: ^Schema_Tree,
	opts: Options,
	max_depth: u64,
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
	rg_nodes, rnerr := make([]u64, nrg, allocator)
	if rnerr != nil { return rnerr }
	defer delete(rg_nodes, allocator)

	Val_Nested_Ctx :: struct {
		src:            []u8,
		meta:           ^File_Meta_Data,
		tree:           ^Schema_Tree,
		base_slab:      []u8,
		name_spans:     []Buf_Span,
		errs:           []tape.Error,
		rg_nodes:       []u64,
		budget:         tape.Budget,
		max_nodes:      u64,
		max_depth:      u64,
		lax_utf8:       bool,
		check_map_dups: bool,
		seed:           u64,
	}
	vctx := Val_Nested_Ctx{
		src            = src,
		meta           = meta,
		tree           = tree,
		base_slab      = base_slab[:],
		name_spans     = name_spans,
		errs           = errs,
		rg_nodes       = rg_nodes,
		budget         = opts.budget,
		max_nodes      = tape.node_limit(opts),
		max_depth      = max_depth,
		lax_utf8       = .Invalid_Utf8 in opts.tolerate,
		check_map_dups = opts.dups == .Refuse && tree_has_str_map(tree),
		seed           = opts.seed,
	}

	run_rg :: proc(c: ^Val_Nested_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc, _: runtime.Allocator) {
		rg := &c.meta.row_groups[idx]
		if aerr := append_base_slab(&ps.slab, c.base_slab); aerr != nil {
			c.errs[idx] = aerr
			return
		}
		tol := false
		steps := u64(0)
		streams, serr := decode_nested_row_group_leaves(c.src, c.tree, rg, nil, &ps.slab, c.lax_utf8, &tol, c.budget, &steps, rg_alloc, nil, ps)
		if serr != nil {
			c.errs[idx] = serr
			return
		}
		defer destroy_leaf_streams(streams, rg_alloc)

		nodes_tmp := make([dynamic]tape.Node, rg_alloc)
		defer delete(nodes_tmp)
		counts_tmp := make([dynamic]tape.Child_Count, rg_alloc)
		defer delete(counts_tmp)
		dup_spill := make([dynamic]build.Dup_Slot, rg_alloc)
		defer delete(dup_spill)

		accum := u64(0)
		if verr := validate_nested_rg_streams(
			c.tree, c.name_spans, streams, int(rg.num_rows), ps.slab[:],
			c.max_nodes, c.max_depth, &steps, 0, c.check_map_dups, c.budget, c.seed,
			&nodes_tmp, &counts_tmp, &dup_spill, &accum,
		); verr != nil {
			c.errs[idx] = verr
			return
		}
		c.rg_nodes[idx] = accum
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, &vctx, run_rg)

	max_nodes := vctx.max_nodes
	total_nodes := u64(1)
	for e, idx in errs {
		if e != nil {
			return e
		}
		if rg_nodes[idx] > max_nodes || total_nodes > max_nodes - rg_nodes[idx] {
			return tape.Exceeded{at = 0, kind = .Nodes}
		}
		total_nodes += rg_nodes[idx]
	}
	return nil
}

@(private = "file")
Nested_RG_Result :: struct #align(tape.CACHE_LINE) {
	slab:      []u8,
	nodes:     [dynamic]tape.Node,
	counts:    [dynamic]tape.Child_Count,
	tolerated: bool,
	saw_date:  bool,
	err:       tape.Error,
}

@(private = "file")
destroy_nested_rg_results :: proc(results: []Nested_RG_Result, allocator: runtime.Allocator) {
	for &rr in results {
		if raw_data(rr.slab) != nil {
			free(raw_data(rr.slab), allocator)
		}
		rr.nodes.allocator = allocator
		rr.counts.allocator = allocator
		delete(rr.nodes)
		delete(rr.counts)
	}
	delete(results, allocator)
}

@(private = "file", require_results)
merge_nested_rg_results :: proc(
	results: []Nested_RG_Result,
	base_slab: []u8,
	f: ^tape.Format,
	opts: Options,
	max_nodes: u64,
	schema_tolerated: bool,
	has_dates: bool,
	has_dup_risk: bool,
	total_rows: int,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	base_slab_len := len(base_slab)
	has_root_count := total_rows >= int(tape.MAX_CHILDREN)
	total_nodes := u64(1)
	total_counts := u64(1 if has_root_count else 0)
	total_slab := u64(base_slab_len)
	tolerated := schema_tolerated
	saw_date := false

	for &rr in results {
		if rr.err != nil {
			return {}, rr.err
		}
		tolerated ||= rr.tolerated
		saw_date ||= rr.saw_date
		rg_bytes := u64(max(len(rr.slab) - base_slab_len, 0))
		if u64(len(rr.nodes)) > max(u64) - total_nodes ||
		   u64(len(rr.counts)) > max(u64) - total_counts ||
		   rg_bytes > max(u64) - total_slab {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
		total_nodes += u64(len(rr.nodes))
		total_counts += u64(len(rr.counts))
		total_slab += rg_bytes
	}
	if total_nodes > max_nodes || total_nodes > u64(max(int)) / size_of(tape.Node) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if total_counts > u64(max(int)) / size_of(tape.Child_Count) || total_slab > u64(max(int)) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	if opts.budget.memory > 0 {
		nb := total_nodes * size_of(tape.Node)
		cb := total_counts * size_of(tape.Child_Count)
		if nb > opts.budget.memory || cb > opts.budget.memory - nb || total_slab > opts.budget.memory - nb - cb {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}

	transferred := false
	nodes_raw, nerr := tape.alloc_exact(int(total_nodes) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:int(total_nodes)]
	defer if err != nil && !transferred { free(raw_data(out_nodes), allocator) }

	out_counts: []tape.Child_Count
	if total_counts > 0 {
		craw, cerr := tape.alloc_exact(int(total_counts) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:int(total_counts)]
	}
	defer if err != nil && !transferred && raw_data(out_counts) != nil { free(raw_data(out_counts), allocator) }

	exact_src, serr := tape.alloc_exact(max(int(total_slab), 1), 8, allocator)
	if serr != nil { return {}, serr }
	defer if err != nil && !transferred { free(raw_data(exact_src), allocator) }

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
		if len(rr.slab) > base_slab_len {
			rg_data := rr.slab[base_slab_len:]
			copy(exact_src[slab_off:], rg_data)
			slab_off += u64(len(rg_data))
		}
		if len(rr.nodes) > 0 {
			dst_slice := out_nodes[node_off:][:len(rr.nodes)]
			copy(dst_slice, rr.nodes[:])
			if slab_delta > 0 {
				#no_bounds_check for &nd in dst_slice {
					kd := nd.kind
					if (kd == .String || kd == .Bytes || kd == .Number) && nd.lo >= u64(base_slab_len) &&
						!(base_slab_len == 0 && nd.lo == 0 && nd.n == 0) {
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

	transferred = true
	return finish_owned_nested_doc(exact_src[:int(total_slab)], out_nodes, out_counts, f, opts, tolerated, has_dates, saw_date, has_dup_risk, allocator)
}

// Builds (or column-pruned scans) a nested-schema Parquet file in parallel across RowGroups.
// Note (`R1 C10`): `budget.nodes` is checked per-RG while workers run and cumulatively across all workers at merge time.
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
	decode_leaves: []bool = nil,
	kept_indices: []int = nil,
	pruned := false,
	has_dup_cols := false,
) -> (doc: tape.Document, err: tape.Error) {
	nrows := int(meta.num_rows)
	max_nodes := tape.node_limit(opts)
	base_slab := make([dynamic]u8, allocator)
	defer delete(base_slab)
	name_spans := store_schema_node_names(tree, &base_slab, opts.budget, allocator) or_return
	defer delete(name_spans, allocator)

	nrg := len(meta.row_groups)
	results, rerr := make([]Nested_RG_Result, nrg, allocator)
	if rerr != nil { return {}, rerr }
	defer destroy_nested_rg_results(results, allocator)

	Par_Nested_Ctx :: struct {
		src:             []u8,
		meta:            ^File_Meta_Data,
		tree:            ^Schema_Tree,
		decode_leaves:   []bool,
		kept_indices:    []int,
		pruned:          bool,
		base_slab:       []u8,
		name_spans:      []Buf_Span,
		results:         []Nested_RG_Result,
		budget:          tape.Budget,
		shared_mem:      u64,
		shared_exceeded: bool,
		max_nodes:       u64,
		max_depth:       u64,
		lax_utf8:        bool,
	}
	pctx := Par_Nested_Ctx{
		src           = src,
		meta          = meta,
		tree          = tree,
		decode_leaves = decode_leaves,
		kept_indices  = kept_indices,
		pruned        = pruned,
		base_slab     = base_slab[:],
		name_spans    = name_spans,
		results       = results,
		budget        = opts.budget,
		shared_mem    = u64(len(base_slab)),
		max_nodes     = max_nodes - 1,
		max_depth     = max_depth,
		lax_utf8      = .Invalid_Utf8 in opts.tolerate,
	}

	run_rg :: proc(c: ^Par_Nested_Ctx, idx: int, ps: ^Parquet_Page_Scratch, rg_alloc, w_alloc: runtime.Allocator) {
		res := &c.results[idx]
		if intrinsics.atomic_load_explicit(&c.shared_exceeded, .Relaxed) {
			res.err = tape.Exceeded{at = 0, kind = .Memory}
			return
		}
		rg := &c.meta.row_groups[idx]
		if aerr := append_base_slab(&ps.slab, c.base_slab); aerr != nil {
			res.err = aerr
			return
		}

		tol := false
		saw_date := false
		steps := u64(0)
		rg_budget := c.budget
		if c.budget.memory > 0 {
			cur := intrinsics.atomic_load_explicit(&c.shared_mem, .Relaxed)
			if cur > c.budget.memory {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				res.err = tape.Exceeded{at = 0, kind = .Memory}
				return
			}
			rg_budget.memory = u64(len(c.base_slab)) + (c.budget.memory - cur)
		}
		streams, serr := decode_nested_row_group_leaves(c.src, c.tree, rg, c.decode_leaves, &ps.slab, c.lax_utf8, &tol, rg_budget, &steps, rg_alloc, &saw_date, ps)
		if serr != nil {
			if ex, is_ex := serr.(tape.Exceeded); is_ex && ex.kind == .Memory {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
			}
			res.err = serr
			return
		}
		defer destroy_leaf_streams(streams, rg_alloc)

		rg_slab_len := len(ps.slab) - len(c.base_slab)
		charged := u64(rg_slab_len)
		if c.budget.memory > 0 && charged > 0 {
			if _, ok := try_charge_shared_mem(&c.shared_mem, charged, c.budget.memory); !ok {
				intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				res.err = tape.Exceeded{at = 0, kind = .Memory}
				return
			}
		}

		nodes_dyn := make([dynamic]tape.Node, w_alloc)
		counts_dyn := make([dynamic]tape.Child_Count, w_alloc)
		ok := false
		defer if !ok {
			delete(nodes_dyn)
			delete(counts_dyn)
		}
		for _ in 0 ..< int(rg.num_rows) {
			row_mem_limit := c.budget.memory
			if c.budget.memory > 0 {
				cur := intrinsics.atomic_load_explicit(&c.shared_mem, .Relaxed)
				if cur > c.budget.memory {
					intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
					res.err = tape.Exceeded{at = 0, kind = .Memory}
					return
				}
				row_mem_limit = charged + (c.budget.memory - cur)
			}
			if eerr := emit_nested_row(c.tree, c.name_spans, streams, &nodes_dyn, &counts_dyn, c.max_nodes, c.max_depth, &steps, 0, c.kept_indices, c.pruned, row_mem_limit, u64(len(ps.slab))); eerr != nil {
				if ex, is_ex := eerr.(tape.Exceeded); is_ex && ex.kind == .Memory {
					intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
				}
				res.err = eerr
				return
			}
			if c.budget.memory > 0 {
				now := u64(rg_slab_len) + u64(len(nodes_dyn)) * size_of(tape.Node) + u64(len(counts_dyn)) * size_of(tape.Child_Count)
				if now > charged {
					if _, ok_mem := try_charge_shared_mem(&c.shared_mem, now - charged, c.budget.memory); !ok_mem {
						intrinsics.atomic_store_explicit(&c.shared_exceeded, true, .Relaxed)
						res.err = tape.Exceeded{at = 0, kind = .Memory}
						return
					}
					charged = now
				}
			}
		}
		if verr := verify_streams_consumed(streams); verr != nil {
			res.err = verr
			return
		}
		if rg_slab_len > 0 {
			res.slab = ps.slab[:]
			ps.slab = {}
			ps.slab.allocator = w_alloc
		}
		res.nodes = nodes_dyn
		res.counts = counts_dyn
		res.tolerated = tol
		res.saw_date = saw_date
		ok = true
	}

	fan_rg_workers(opts.runner, nrg, opts.budget, allocator, &pctx, run_rg)

	return merge_nested_rg_results(results, base_slab[:], f, opts, max_nodes, schema_tolerated, tree_has_dates(tree), has_dup_cols || tree_has_str_map(tree), nrows, allocator)
}
