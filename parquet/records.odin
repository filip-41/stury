package parquet

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming row-by-row `Records` reader over Apache Parquet files.
// Decodes at most ONE `RowGroup` into memory at a time, yielding row `tape.Document`s allocated
// in `r.block` (reused across batch calls, bounded peak memory). Supports both flat and nested schemas.

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	alloc:         runtime.Allocator,
	inited:        bool,
	meta:          File_Meta_Data,
	tree:          Schema_Tree,
	rg_idx:        int,
	row_in_rg:     int,
	steps:         u64,
	// Currently loaded single RowGroup state.
	schema_tolerated: bool,
	loaded_rg:        int,
	cur_slab:      []u8,
	cur_tolerated: bool,
	cur_names:          []Buf_Span,
	cur_keep_cols:      []bool,        // nil when all top-level columns are loaded for `loaded_rg`
	cur_kept_count:     int,           // number of loaded top-level columns in `loaded_rg`
	cur_kept_indices:   []int,         // ascending kept top-level column indices when pruned
	cur_flat_cols:      [][]tape.Node, // used when `tree.is_flat`
	cur_streams:        []Leaf_Stream, // used when `!tree.is_flat`
	// Persistent demand scratch buffers reused across `records_scan` calls.
	demand_keep_buf:    [dynamic]bool,
	demand_missing_buf: [dynamic]string,
	// Retired slabs kept alive until the next `records_scan` call (when one call spans RowGroups).
	retired_slabs:      [dynamic][]u8,
}

#assert(offset_of(Records, records) == 0)

@(private = "file")
free_loaded_rg :: proc(r: ^Records, retire_slab: bool) -> bool {
	if r.loaded_rg < 0 {
		return true
	}
	for c in r.cur_flat_cols {
		delete(c, r.alloc)
	}
	delete(r.cur_flat_cols, r.alloc)
	r.cur_flat_cols = nil
	destroy_leaf_streams(r.cur_streams, r.alloc)
	r.cur_streams = nil
	delete(r.cur_names, r.alloc)
	r.cur_names = nil
	delete(r.cur_keep_cols, r.alloc)
	r.cur_keep_cols = nil
	delete(r.cur_kept_indices, r.alloc)
	r.cur_kept_indices = nil
	r.cur_kept_count = 0
	ok := true
	if raw_data(r.cur_slab) != nil {
		if retire_slab {
			if _, aerr := append(&r.retired_slabs, r.cur_slab); aerr != nil {
				// Keep `r.cur_slab` attached to `r` so docs already filled in this batch remain valid until `records_release`.
				r.err, r.at = aerr, .Done
				return false
			}
		} else {
			free(raw_data(r.cur_slab), r.alloc)
		}
	}
	r.cur_slab = nil
	r.cur_tolerated = false
	r.loaded_rg = -1
	return ok
}

@(private = "file")
free_retired_slabs :: proc(r: ^Records) {
	for s in r.retired_slabs {
		if raw_data(s) != nil {
			free(raw_data(s), r.alloc)
		}
	}
	clear(&r.retired_slabs)
}

@(private = "file")
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	_ = free_loaded_rg(r, false)
	free_retired_slabs(r)
	delete(r.retired_slabs)
	delete(r.demand_keep_buf)
	delete(r.demand_missing_buf)
	destroy_schema_tree(&r.tree)
	destroy_file_meta(&r.meta)
	r.inited = false
}

// Opens a streaming row reader over a Parquet buffer.
// Accepts `.Elements`, `.Lines`, or `.Concatenated` framing (with empty `path`).
records_open :: proc(src: []u8, framing := tape.Framing.Elements, spec := Spec.Parquet, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.loaded_rg = spec, -1
	if build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, {.Elements, .Lines, .Concatenated}, {}, records_release) && len(path) > 0 {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
	}
	return r
}

@(private = "file")
records_ensure_init :: proc(r: ^Records, allocator: runtime.Allocator) -> bool {
	if r.at == .Done {
		return false
	}
	if r.inited {
		return true
	}
	r.alloc = allocator
	r.retired_slabs.allocator = allocator
	r.demand_keep_buf.allocator = allocator
	r.demand_missing_buf.allocator = allocator
	meta, merr := parse_footer(r.src, allocator, r.opts.budget)
	if merr != nil {
		r.err, r.at = merr, .Done
		return false
	}
	if uerr := check_schema_utf8(meta.schema, .Invalid_Utf8 in r.opts.tolerate, &r.schema_tolerated); uerr != nil {
		destroy_file_meta(&meta)
		r.err, r.at = uerr, .Done
		return false
	}
	tree, terr := build_schema_tree(&meta, tape.read_depth(r.opts), allocator)
	if terr != nil {
		destroy_file_meta(&meta)
		r.err, r.at = terr, .Done
		return false
	}
	if r.opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		destroy_schema_tree(&tree)
		destroy_file_meta(&meta)
		r.err, r.at = fault_at(0, .Duplicate_Column), .Done
		return false
	}
	if len(meta.row_groups) > 0 {
		if rerr := reserve(&r.retired_slabs, len(meta.row_groups)); rerr != nil {
			destroy_schema_tree(&tree)
			destroy_file_meta(&meta)
			r.err, r.at = rerr, .Done
			return false
		}
	}
	r.meta = meta
	r.tree = tree
	r.rg_idx = 0
	r.row_in_rg = 0
	r.inited = true
	r.at = .Open
	return true
}

@(private = "file", require_results)
analyze_row_demand_tree :: proc(demand: ^tape.Demand, tree: ^Schema_Tree, keep_cols: []bool, missing_names: ^[dynamic]string) -> (all_cols: bool, err: tape.Error) {
	clear(missing_names)
	ncols := len(keep_cols)
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 {
		for i in 0 ..< ncols { keep_cols[i] = true }
		return true, nil
	}
	schema_root := &tree.nodes[tree.root]
	for cidx, ci in schema_root.children {
		if tree.nodes[cidx].name_invalid_utf8 {
			keep_cols[ci] = true
		}
	}
	if root.n_edges == 0 {
		for k in keep_cols {
			if !k {
				return false, nil
			}
		}
		return true, nil
	}
	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		if name, is_name := e.step.(tape.Name); is_name {
			sname := string(name)
			matched := false
			for cidx, ci in schema_root.children {
				if schema_node_name_equals(&tree.nodes[cidx], sname) {
					keep_cols[ci] = true
					matched = true
				}
			}
			if !matched {
				seen := false
				for prev in missing_names^ {
					if prev == sname {
						seen = true
						break
					}
				}
				if !seen {
					if _, aerr := append(missing_names, sname); aerr != nil {
						return false, aerr
					}
				}
			}
		} else {
			for i in 0 ..< ncols { keep_cols[i] = true }
			clear(missing_names)
			return true, nil
		}
	}
	for k in keep_cols {
		if !k {
			return false, nil
		}
	}
	clear(missing_names)
	return true, nil
}

@(private = "file", require_results)
finalize_pruned_row_doc :: proc(
	qdoc: ^tape.Document,
	ncols_total: int,
	missing_names: []string,
	dups: tape.Duplicates,
	balloc: runtime.Allocator,
) -> tape.Error {
	qdoc.nodes[0].spelling = (qdoc.nodes[0].spelling & tape.CONTAINER_STYLE) | tape.CONTAINER_PARTIAL | u16(min(ncols_total, int(tape.MAX_CHILDREN)))
	if ncols_total >= int(tape.MAX_CHILDREN) {
		if len(qdoc.counts) > 0 && qdoc.counts[0].node == tape.ROOT {
			qdoc.counts[0].count = u32(ncols_total)
		} else {
			need_n := len(qdoc.counts) + 1
			craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return cerr }
			new_counts := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
			new_counts[0] = {node = tape.ROOT, count = u32(ncols_total)}
			copy(new_counts[1:], qdoc.counts)
			qdoc.counts = new_counts
		}
	}
	if len(missing_names) > 0 {
		old := qdoc.partial
		paths := max(len(old.starts) - 1, 0) if old != nil else 0
		old_answers := old.answers if old != nil else nil
		old_kept := old.kept if old != nil else nil
		old_missing := old.missing if old != nil else nil
		old_names := old.names if old != nil else nil
		use_dups := old.dups if old != nil else dups
		facts := old.facts if old != nil else true
		add_bytes := 0
		for m in missing_names {
			add_bytes += len(m)
		}
		p, perr := tape.partial_block(
			paths,
			len(old_answers),
			len(old_kept),
			len(missing_names) + len(old_missing),
			add_bytes + len(old_names),
			use_dups,
			balloc,
		)
		if perr != nil { return perr }
		p.facts = facts
		if old != nil {
			copy(p.starts, old.starts)
			copy(p.answers, old_answers)
			copy(p.kept, old_kept)
		}
		nw := 0
		for m, i in missing_names {
			copy(p.names[nw:], m)
			p.missing[i] = {node = tape.ROOT, lo = u32(nw), n = u32(len(m))}
			nw += len(m)
		}
		if len(old_missing) > 0 {
			copy(p.names[nw:], old_names)
			for om, i in old_missing {
				p.missing[len(missing_names) + i] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			}
		}
		qdoc.partial = p
	}
	return nil
}

@(private = "file")
keep_cols_covered :: proc "contextless" (loaded: []bool, want: []bool, want_all: bool) -> bool {
	if loaded == nil {
		return true
	}
	if want_all || len(loaded) != len(want) {
		return false
	}
	for w, i in want {
		if w && !loaded[i] {
			return false
		}
	}
	return true
}

@(private = "file")
records_load_rg :: proc(r: ^Records, rgi: int, retire_prev: bool, keep_cols: []bool = nil, all_cols := true) -> bool {
	if r.loaded_rg == rgi && keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		return true
	}
	if !free_loaded_rg(r, retire_prev) {
		return false
	}
	rg := &r.meta.row_groups[rgi]
	if rg.num_rows > i64(max(int)) {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Memory}, .Done
		return false
	}
	rg_rows := int(rg.num_rows)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	tolerated := false

	ncols_top := len(r.tree.nodes[r.tree.root].children)
	saved_keep: []bool
	saved_kept_indices: []int
	kept_n := ncols_top
	if !all_cols && len(keep_cols) > 0 {
		sk, skerr := make([]bool, len(keep_cols), r.alloc)
		if skerr != nil {
			r.err, r.at = skerr, .Done
			return false
		}
		copy(sk, keep_cols)
		saved_keep = sk
		kept_n = 0
		for k in saved_keep {
			if k { kept_n += 1 }
		}
		if kept_n > 0 {
			ki, kierr := make([]int, kept_n, r.alloc)
			if kierr != nil {
				delete(saved_keep, r.alloc)
				r.err, r.at = kierr, .Done
				return false
			}
			w := 0
			for k, ci in saved_keep {
				if k {
					ki[w] = ci
					w += 1
				}
			}
			saved_kept_indices = ki
		}
	}

	slab := make([dynamic]u8, r.alloc)
	defer delete(slab)

	names, nerr := store_schema_node_names(&r.tree, &slab, r.opts.budget, r.alloc)
	if nerr != nil {
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		r.err, r.at = nerr, .Done
		return false
	}

	if r.tree.is_flat {
		ncols := len(r.tree.leaves)
		mem_cap := effective_decomp_limit(r.opts.budget)
		if kept_n > 0 && (u64(rg_rows) > mem_cap / size_of(tape.Node) || u64(rg_rows) * size_of(tape.Node) > mem_cap / u64(kept_n)) {
			delete(saved_keep, r.alloc)
			delete(saved_kept_indices, r.alloc)
			delete(names, r.alloc)
			r.err, r.at = tape.Exceeded{at = 0, kind = .Memory}, .Done
			return false
		}
		flat_cols, ferr := make([][]tape.Node, ncols, r.alloc)
		if ferr != nil {
			delete(saved_keep, r.alloc)
			delete(saved_kept_indices, r.alloc)
			delete(names, r.alloc)
			r.err, r.at = ferr, .Done
			return false
		}
		decomp_buf := make([dynamic]u8, r.alloc)
		defer delete(decomp_buf)
		def_buf := make([dynamic]u32, r.alloc)
		defer delete(def_buf)
		rep_buf := make([dynamic]u32, r.alloc)
		defer delete(rep_buf)
		idx_buf := make([dynamic]u32, r.alloc)
		defer delete(idx_buf)
		zdec: zstd.Decoder
		defer zstd.decoder_destroy(&zdec)

		for &lf, ci in r.tree.leaves {
			if saved_keep != nil && !saved_keep[ci] {
				continue
			}
			cnodes, cnerr := make([]tape.Node, rg_rows, r.alloc)
			if cnerr != nil {
				for c in flat_cols { delete(c, r.alloc) }
				delete(flat_cols, r.alloc)
				delete(saved_keep, r.alloc)
				delete(saved_kept_indices, r.alloc)
				delete(names, r.alloc)
				r.err, r.at = cnerr, .Done
				return false
			}
			flat_cols[ci] = cnodes
			if derr := decode_chunk_pages(
				r.src,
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
				&tolerated,
				r.opts.budget,
				&r.steps,
				&decomp_buf,
				&def_buf,
				&rep_buf,
				&idx_buf,
				nil,
				r.alloc,
				&zdec,
			); derr != nil {
				for c in flat_cols { delete(c, r.alloc) }
				delete(flat_cols, r.alloc)
				delete(saved_keep, r.alloc)
				delete(saved_kept_indices, r.alloc)
				delete(names, r.alloc)
				r.err, r.at = derr, .Done
				return false
			}
		}
		exact, eerr := tape.alloc_exact(max(len(slab), 1), 8, r.alloc)
		if eerr != nil {
			for c in flat_cols { delete(c, r.alloc) }
			delete(flat_cols, r.alloc)
			delete(saved_keep, r.alloc)
			delete(saved_kept_indices, r.alloc)
			delete(names, r.alloc)
			r.err, r.at = eerr, .Done
			return false
		}
		if len(slab) > 0 { copy(exact, slab[:]) }
		r.cur_slab = exact[:len(slab)]
		r.cur_names = names
		r.cur_keep_cols = saved_keep
		r.cur_kept_count = kept_n
		r.cur_kept_indices = saved_kept_indices
		r.cur_flat_cols = flat_cols
		r.cur_tolerated = tolerated
		r.loaded_rg = rgi
		return true
	}

	decode_leaves: []bool
	if saved_keep != nil {
		dl, dlerr := make([]bool, len(r.tree.leaves), r.alloc)
		if dlerr != nil {
			delete(saved_keep, r.alloc)
			delete(saved_kept_indices, r.alloc)
			delete(names, r.alloc)
			r.err, r.at = dlerr, .Done
			return false
		}
		root_node := &r.tree.nodes[r.tree.root]
		for ci in saved_kept_indices {
			cidx := root_node.children[ci]
			cn := &r.tree.nodes[cidx]
			for li in cn.leaf_lo ..< cn.leaf_hi {
				dl[li] = true
			}
		}
		decode_leaves = dl
	}
	defer delete(decode_leaves, r.alloc)

	streams, serr := decode_nested_row_group_leaves(r.src, &r.tree, rg, decode_leaves, &slab, lax_utf8, &tolerated, r.opts.budget, &r.steps, nil, r.alloc)
	if serr != nil {
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		delete(names, r.alloc)
		r.err, r.at = serr, .Done
		return false
	}
	// If reloading the active RowGroup mid-way (e.g. wider demand), advance leaf stream cursors past emitted rows.
	if r.rg_idx == rgi && r.row_in_rg > 0 {
		skip_nodes := make([dynamic]tape.Node, r.alloc)
		defer delete(skip_nodes)
		skip_counts := make([dynamic]tape.Child_Count, r.alloc)
		defer delete(skip_counts)
		max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
		max_depth := tape.read_depth(r.opts)
		for _ in 0 ..< r.row_in_rg {
			clear(&skip_nodes)
			clear(&skip_counts)
			if aerr := emit_nested_row(&r.tree, names, streams, &skip_nodes, &skip_counts, max_nodes, max_depth, &r.steps, r.opts.budget.steps, saved_kept_indices, saved_keep != nil); aerr != nil {
				destroy_leaf_streams(streams, r.alloc)
				delete(saved_keep, r.alloc)
				delete(saved_kept_indices, r.alloc)
				delete(names, r.alloc)
				r.err, r.at = aerr, .Done
				return false
			}
		}
	}
	exact, eerr := tape.alloc_exact(max(len(slab), 1), 8, r.alloc)
	if eerr != nil {
		destroy_leaf_streams(streams, r.alloc)
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		delete(names, r.alloc)
		r.err, r.at = eerr, .Done
		return false
	}
	if len(slab) > 0 { copy(exact, slab[:]) }
	r.cur_slab = exact[:len(slab)]
	r.cur_names = names
	r.cur_keep_cols = saved_keep
	r.cur_kept_count = kept_n
	r.cur_kept_indices = saved_kept_indices
	r.cur_streams = streams
	r.cur_tolerated = tolerated
	r.loaded_rg = rgi
	return true
}

// Validates all rows across RowGroups, recording any faulting record in `out` and counting every row in `r.index`.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	for r.rg_idx < len(r.meta.row_groups) {
		rg := &r.meta.row_groups[r.rg_idx]
		if !records_load_rg(r, r.rg_idx, false) {
			if len(out) > 0 {
				lo := u64(max(rg.file_offset, 0))
				out[0] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0)), err = r.err}
				return 1
			}
			return 0
		}
		if !r.tree.is_flat {
			// Verify Dremel assembly across all rows in this RowGroup.
			nodes_tmp := make([dynamic]tape.Node, allocator)
			defer delete(nodes_tmp)
			counts_tmp := make([dynamic]tape.Child_Count, allocator)
			defer delete(counts_tmp)
			check_map_dups := r.opts.dups == .Refuse && tree_has_str_map(&r.tree)
			dup_spill := make([dynamic]Row_Dup_Slot, allocator)
			defer delete(dup_spill)
			max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
			max_depth := tape.read_depth(r.opts)
			for _ in 0 ..< int(rg.num_rows) {
				clear(&nodes_tmp)
				clear(&counts_tmp)
				if aerr := emit_nested_row(&r.tree, r.cur_names, r.cur_streams, &nodes_tmp, &counts_tmp, max_nodes, max_depth, &r.steps, r.opts.budget.steps); aerr != nil {
					r.err, r.at = aerr, .Done
					if len(out) > 0 {
						lo := u64(max(rg.file_offset, 0))
						out[0] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0)), err = aerr}
						return 1
					}
					return 0
				}
				if check_map_dups {
					if derr := validate_row_no_dup_keys(r.cur_slab, nodes_tmp[:], &r.steps, r.opts.budget, &dup_spill); derr != nil {
						r.err, r.at = derr, .Done
						if len(out) > 0 {
							lo := u64(max(rg.file_offset, 0))
							out[0] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0)), err = derr}
							return 1
						}
						return 0
					}
				}
			}
			if verr := verify_streams_consumed(r.cur_streams); verr != nil {
				r.err, r.at = verr, .Done
				if len(out) > 0 {
					lo := u64(max(rg.file_offset, 0))
					out[0] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0)), err = verr}
					return 1
				}
				return 0
			}
		}
		r.index += u64(rg.num_rows)
		r.rg_idx += 1
	}
	r.at = .Done
	return 0
}

// Finds `path` inside each streamed row (for uncompressed flat columns; refuses compressed/encoded where no raw span exists).
@(require_results)
records_find :: proc(r: ^Records, path: []tape.Step, out: []tape.Record, answers: []tape.Span_Answer, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	_ = read
	if !records_ensure_init(r, allocator) {
		return 0
	}
	f := &FORMATS[r.spec]
	if !tape.path_dups(f, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	limit := min(len(out), len(answers))
	if limit == 0 {
		return 0
	}
	stack_path: [8]tape.Step
	full_path: []tape.Step
	heap_path: []tape.Step
	if len(path) > 0 {
		if 1 + len(path) <= len(stack_path) {
			full_path = stack_path[:1 + len(path)]
		} else {
			hp, perr := make([]tape.Step, 1 + len(path), allocator)
			if perr != nil {
				r.err, r.at = perr, .Done
				return 0
			}
			heap_path = hp
			full_path = hp
		}
		copy(full_path[1:], path)
	}
	defer delete(heap_path, allocator)

	filled := 0
	for filled < limit && r.rg_idx < len(r.meta.row_groups) {
		rg := &r.meta.row_groups[r.rg_idx]
		if r.row_in_rg >= int(rg.num_rows) {
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		lo := u64(max(rg.file_offset, 0))
		hi := lo + u64(max(rg.total_compressed_size, 0))
		if len(path) == 0 {
			out[filled] = {lo = lo, hi = hi}
			answers[filled] = {lo = lo, hi = hi, kind = .Object, outcome = .Found}
			filled += 1
			r.row_in_rg += 1
			r.index += 1
			continue
		}
		if r.index > u64(max(int)) {
			r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
			return filled
		}
		full_path[0] = tape.Index(int(r.index))
		ans, ferr := find_in_meta(r.src, &r.meta, &r.tree, full_path, f, r.opts, allocator)
		if ferr != nil {
			r.err, r.at = ferr, .Done
			return filled
		}
		out[filled] = {lo = lo, hi = hi}
		answers[filled] = ans
		filled += 1
		r.row_in_rg += 1
		r.index += 1
	}
	if r.rg_idx >= len(r.meta.row_groups) {
		r.at = .Done
	}
	return filled
}

// Streams row `tape.Document`s into `docs` (allocated inside `r.block`, valid until the next call or `tape.destroy_records`).
// When `demand` is non-nil, projects each row document through `demand` via `build.query`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	_ = read
	if !records_ensure_init(r, allocator) {
		return 0
	}
	f := &FORMATS[r.spec]
	if demand != nil && !tape.path_dups(f, r.opts) {
		r.err, r.at = tape.Bad_Option{"dups"}, .Done
		return 0
	}
	limit := min(len(out), len(docs))
	if limit == 0 {
		return 0
	}
	free_retired_slabs(r)
	balloc := tape.record_block_batch(&r.block, allocator)

	ncols_total := len(r.tree.nodes[r.tree.root].children)
	keep_cols: []bool
	all_cols := true
	clear(&r.demand_missing_buf)
	defer clear(&r.demand_missing_buf)
	if demand != nil && ncols_total > 0 {
		if len(r.demand_keep_buf) < ncols_total {
			if rerr := resize(&r.demand_keep_buf, ncols_total); rerr != nil {
				r.err, r.at = rerr, .Done
				return 0
			}
		}
		keep_cols = r.demand_keep_buf[:ncols_total]
		runtime.mem_zero(raw_data(keep_cols), ncols_total * size_of(bool))
		aerr: tape.Error
		all_cols, aerr = analyze_row_demand_tree(demand, &r.tree, keep_cols, &r.demand_missing_buf)
		if aerr != nil {
			r.err, r.at = aerr, .Done
			return 0
		}
	}

	for r.rg_idx < len(r.meta.row_groups) && r.row_in_rg >= int(r.meta.row_groups[r.rg_idx].num_rows) {
		r.rg_idx += 1
		r.row_in_rg = 0
	}
	if r.rg_idx < len(r.meta.row_groups) && r.loaded_rg == r.rg_idx && !keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		if !records_load_rg(r, r.rg_idx, false, keep_cols, all_cols) {
			return 0
		}
	}

	dups := tape.read_dups(f, r.opts.dups)
	max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	max_depth := tape.read_depth(r.opts)
	filled := 0

	for filled < limit && r.rg_idx < len(r.meta.row_groups) {
		rg := &r.meta.row_groups[r.rg_idx]
		if r.row_in_rg >= int(rg.num_rows) {
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		if r.loaded_rg != r.rg_idx {
			if !records_load_rg(r, r.rg_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}

		row_doc, rerr := build_row_doc(r, f, r.row_in_rg, max_nodes, max_depth, balloc)
		if rerr != nil {
			r.err, r.at = rerr, .Done
			return filled
		}

		if demand != nil {
			qdoc, qerr := build.query(tape.Reader{doc = &row_doc}, demand, r.opts, balloc)
			if qerr != nil {
				r.err, r.at = qerr, .Done
				return filled
			}
			if r.cur_kept_count < ncols_total && len(qdoc.nodes) > 0 {
				if ferr := finalize_pruned_row_doc(&qdoc, ncols_total, r.demand_missing_buf[:], dups, balloc); ferr != nil {
					r.err, r.at = ferr, .Done
					return filled
				}
			}
			docs[filled] = qdoc
		} else {
			docs[filled] = row_doc
		}
		lo := u64(max(rg.file_offset, 0))
		out[filled] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0))}
		filled += 1
		r.row_in_rg += 1
		r.index += 1
		if !r.tree.is_flat && r.row_in_rg == int(rg.num_rows) {
			if verr := verify_streams_consumed(r.cur_streams); verr != nil {
				r.err, r.at = verr, .Done
				return filled
			}
		}
	}

	if r.rg_idx >= len(r.meta.row_groups) {
		r.at = .Done
	}
	return filled
}

@(private = "file", require_results)
build_row_doc :: proc(
	r: ^Records,
	f: ^tape.Format,
	row: int,
	max_nodes: u64,
	max_depth: u64,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	flags: tape.Doc_Flags
	if r.cur_tolerated || r.schema_tolerated { flags += {.Tolerated} }
	pruned := r.cur_keep_cols != nil

	if r.tree.is_flat {
		root := &r.tree.nodes[r.tree.root]
		kept := r.cur_kept_count
		total := 1 + 2 * kept
		if u64(total) > max_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
		row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
		nodes[0] = {n = u32(total), kind = .Object, role = .Value, spelling = row_sp}
		counts: []tape.Child_Count
		if kept >= int(tape.MAX_CHILDREN) {
			craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
			if cerr != nil { return {}, cerr }
			counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
			counts[0] = {node = tape.ROOT, count = u32(kept)}
		}
		w := 1
		if pruned {
			#no_bounds_check for ci in r.cur_kept_indices {
				cidx := root.children[ci]
				ns := r.cur_names[cidx]
				ksp := schema_node_key_spelling(&r.tree.nodes[cidx])
				nodes[w] = {lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}
				w += 1
				nodes[w] = r.cur_flat_cols[ci][row]
				w += 1
			}
		} else {
			#no_bounds_check for cidx, ci in root.children {
				ns := r.cur_names[cidx]
				ksp := schema_node_key_spelling(&r.tree.nodes[cidx])
				nodes[w] = {lo = ns.lo, n = ns.n, kind = .String, role = .Key, spelling = ksp}
				w += 1
				nodes[w] = r.cur_flat_cols[ci][row]
				w += 1
			}
		}
		doc = {
			src        = r.cur_slab,
			nodes      = nodes,
			format     = f,
			flags      = flags,
			counts     = counts,
			root_close = u64(len(r.cur_slab)),
			allocator  = balloc,
		}
		if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
			return {}, derr
		}
		return doc, nil
	}

	nodes_dyn := make([dynamic]tape.Node, r.alloc)
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, r.alloc)
	defer delete(counts_dyn)
	emit_nested_row(&r.tree, r.cur_names, r.cur_streams, &nodes_dyn, &counts_dyn, max_nodes, max_depth, &r.steps, r.opts.budget.steps, r.cur_kept_indices, pruned) or_return

	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), balloc)
	if nerr != nil { return {}, nerr }
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn[:])

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
		if cerr != nil { return {}, cerr }
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn[:])
	}
	doc = {
		src        = r.cur_slab,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		counts     = out_counts,
		root_close = u64(len(r.cur_slab)),
		allocator  = balloc,
	}
	if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
		return {}, derr
	}
	return doc, nil
}
