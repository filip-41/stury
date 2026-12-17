package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming row-by-row `Records` reader over Apache Parquet files.
// Decodes at most one `RowGroup` into memory at a time, yielding row `tape.Document`s allocated
// in `r.block` (reused across batch calls, bounded peak memory). Supports both flat and nested schemas.

Records :: struct {
	using records: tape.Records,
	spec:          Spec,
	alloc:         runtime.Allocator,
	inited:        bool,
	has_dup_cols:  bool,
	meta:          File_Meta_Data,
	tree:          Schema_Tree,
	rg_idx:        int,
	rg_end:        int,          // exclusive upper RowGroup bound (-1 = all RGs)
	row_in_rg:     int,
	filter:        ^Stat_Filter, // optional borrowed pushdown filter (caller keeps alive)
	steps:         u64,
	rg_lo:         int,
	bytes_pruned:  u64,
	// Currently loaded single RowGroup state.
	schema_tolerated:   bool,
	loaded_rg:          int,
	cur_slab:           []u8,
	cur_tolerated:      bool,
	cur_saw_date:       bool,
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

@(private)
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
	r.cur_saw_date = false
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
	r.spec, r.loaded_rg, r.rg_end = spec, -1, -1
	if build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, {.Elements, .Lines, .Concatenated}, {}, records_release) && len(path) > 0 {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
	}
	return r
}

// Opens a streaming row reader over RowGroups `[rg_lo, rg_hi)` (exclusive) with an optional borrowed `Stat_Filter`.
records_open_range :: proc(
	src: []u8,
	rg_lo, rg_hi: int,
	filter: ^Stat_Filter = nil,
	framing := tape.Framing.Elements,
	spec := Spec.Parquet,
	opts := Options{},
) -> (r: Records) {
	r = records_open(src, framing, spec, opts)
	r.rg_lo = max(rg_lo, 0)
	r.rg_idx = max(rg_lo, 0)
	r.rg_end = rg_hi
	r.filter = filter
	return r
}

// Total logical rows across the configured RowGroup range `[rg_lo, rg_end)`.
records_total_rows :: proc "contextless" (r: ^Records) -> u64 {
	if r == nil || !r.inited {
		return 0
	}
	lo := clamp(r.rg_lo, 0, len(r.meta.row_groups))
	hi := clamp(r.rg_end, lo, len(r.meta.row_groups))
	total := u64(0)
	for i in lo ..< hi {
		total += u64(max(r.meta.row_groups[i].num_rows, 0))
	}
	return total
}

// Returns the number of RowGroups in `src` after running the same footer, schema UTF-8,
// schema tree, and duplicate-column checks as `records_scan`.
@(require_results)
row_group_count :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (count: int, err: tape.Error) {
	if u8(spec) > u8(max(Spec)) {
		return 0, tape.Bad_Option{"spec"}
	}
	meta, merr := parse_footer(src, allocator, opts.budget)
	if merr != nil {
		return 0, merr
	}
	defer destroy_file_meta(&meta)
	tolerated := false
	if uerr := check_schema_utf8(meta.schema, .Invalid_Utf8 in opts.tolerate, &tolerated); uerr != nil {
		return 0, uerr
	}
	tree, terr := build_schema_tree(&meta, tape.read_depth(opts), allocator)
	if terr != nil {
		return 0, terr
	}
	defer destroy_schema_tree(&tree)
	if opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		return 0, fault_at(0, .Duplicate_Column)
	}
	return len(meta.row_groups), nil
}

// Counts total rows from Parquet footer metadata after running the same footer, schema UTF-8,
// schema tree, and duplicate-column checks as `records_scan`.
@(require_results)
count_rows :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (count: u64, err: tape.Error) {
	if u8(spec) > u8(max(Spec)) {
		return 0, tape.Bad_Option{"spec"}
	}
	meta, merr := parse_footer(src, allocator, opts.budget)
	if merr != nil {
		return 0, merr
	}
	defer destroy_file_meta(&meta)
	tolerated := false
	if uerr := check_schema_utf8(meta.schema, .Invalid_Utf8 in opts.tolerate, &tolerated); uerr != nil {
		return 0, uerr
	}
	tree, terr := build_schema_tree(&meta, tape.read_depth(opts), allocator)
	if terr != nil {
		return 0, terr
	}
	defer destroy_schema_tree(&tree)
	if opts.dups == .Refuse && tree_has_duplicate_column(&tree) {
		return 0, fault_at(0, .Duplicate_Column)
	}
	for &rg in meta.row_groups {
		if rg.num_rows < 0 || u64(rg.num_rows) > max(u64) - count {
			return 0, fault_at(0, .Bad_Footer)
		}
		count += u64(rg.num_rows)
	}
	return count, nil
}

@(private)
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
	has_dup := tree_has_duplicate_column(&tree)
	if r.opts.dups == .Refuse && has_dup {
		destroy_schema_tree(&tree)
		destroy_file_meta(&meta)
		r.err, r.at = fault_at(0, .Duplicate_Column), .Done
		return false
	}
	r.has_dup_cols = has_dup
	end_rg := len(meta.row_groups) if r.rg_end < 0 else clamp(r.rg_end, 0, len(meta.row_groups))
	start_rg := clamp(r.rg_idx, 0, end_rg)
	if end_rg > start_rg {
		if rerr := reserve(&r.retired_slabs, end_rg - start_rg); rerr != nil {
			destroy_schema_tree(&tree)
			destroy_file_meta(&meta)
			r.err, r.at = rerr, .Done
			return false
		}
	}
	r.meta = meta
	r.tree = tree
	r.rg_idx = start_rg
	r.rg_end = end_rg
	r.row_in_rg = 0
	r.inited = true
	if r.rg_idx >= r.rg_end {
		r.at = .Done
		return false
	}
	r.at = .Open
	return true
}

@(private = "file")
record_rg_error :: proc(r: ^Records, rg: ^Row_Group, out: []tape.Record, err: tape.Error) -> int {
	r.err, r.at = err, .Done
	if len(out) > 0 {
		lo := u64(max(rg.file_offset, 0))
		out[0] = {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0)), err = err}
		return 1
	}
	return 0
}

// Validates all rows across RowGroups, recording any faulting record in `out` and counting every row in `r.index`.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	for r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		if !records_load_rg(r, r.rg_idx, false) {
			return record_rg_error(r, rg, out, r.err)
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
					return record_rg_error(r, rg, out, aerr)
				}
				if check_map_dups {
					if derr := validate_row_no_dup_keys(r.cur_slab, nodes_tmp[:], &r.steps, r.opts.budget, &dup_spill); derr != nil {
						return record_rg_error(r, rg, out, derr)
					}
				}
			}
			if verr := verify_streams_consumed(r.cur_streams); verr != nil {
				return record_rg_error(r, rg, out, verr)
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
	for filled < limit && r.rg_idx < r.rg_end {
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
	if r.rg_idx >= r.rg_end {
		r.at = .Done
	}
	return filled
}

@(private = "file", require_results)
skip_nested_row_streams :: proc "contextless" (streams: []Leaf_Stream) -> tape.Error #no_bounds_check {
	for &ls in streams {
		if ls.vals == nil { continue }
		if ls.cursor >= len(ls.vals) {
			return fault_at(0, .Bad_Data)
		}
		if ls.reps == nil {
			ls.cursor += 1
			continue
		}
		if ls.reps[ls.cursor] != 0 {
			return fault_at(0, .Bad_Data)
		}
		ls.cursor += 1
		for ls.cursor < len(ls.vals) && ls.reps[ls.cursor] != 0 {
			ls.cursor += 1
		}
	}
	return nil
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

	pred_buf: [tape.MAX_PUSHED_PREDS]Resolved_Pred = ---
	n_preds := 0
	filter_rows := false
	if r.filter != nil && len(r.filter.preds) > 0 {
		always_false: bool
		n_preds, always_false = resolve_stat_preds(&r.tree, r.filter, r.has_dup_cols, pred_buf[:])
		if always_false {
			for i in r.rg_idx ..< r.rg_end {
				r.bytes_pruned += u64(max(r.meta.row_groups[i].total_compressed_size, 0))
			}
			r.rg_idx = r.rg_end
			r.at = .Done
			return 0
		}
		filter_rows = n_preds > 0 && r.filter.filter_rows
	}
	active_preds := pred_buf[:n_preds]
	if filter_rows && !all_cols && len(keep_cols) > 0 {
		for rp in active_preds {
			keep_cols[rp.col_idx] = true
		}
		all_kept := true
		for k in keep_cols {
			if !k { all_kept = false; break }
		}
		if all_kept {
			all_cols = true
		}
	}

	for r.rg_idx < r.rg_end && r.row_in_rg >= int(r.meta.row_groups[r.rg_idx].num_rows) {
		r.rg_idx += 1
		r.row_in_rg = 0
	}
	if r.rg_idx < r.rg_end && r.loaded_rg == r.rg_idx && !build.keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		if !records_load_rg(r, r.rg_idx, false, keep_cols, all_cols) {
			return 0
		}
	}

	dups := tape.read_dups(f, r.opts.dups)
	max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	max_depth := tape.read_depth(r.opts)
	filled := 0

	if demand != nil && r.tree.is_flat && !r.has_dup_cols && r.opts.budget.steps == 0 && can_fast_project_flat_row(demand, ncols_total, dups) {
		if n_preds == 0 {
			return records_scan_flat_fast(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc)
		}
		return records_scan_flat_fast_filtered(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc, active_preds, filter_rows)
	}

	for filled < limit && r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		if r.row_in_rg >= int(rg.num_rows) {
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		if r.row_in_rg == 0 && n_preds > 0 && !resolved_rg_may_match(rg, &r.tree, active_preds, .Invalid_Utf8 in r.opts.tolerate) {
			r.bytes_pruned += u64(max(rg.total_compressed_size, 0))
			r.rg_idx += 1
			continue
		}
		if r.loaded_rg != r.rg_idx {
			if !records_load_rg(r, r.rg_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}

		if filter_rows {
			matched := true
			if r.tree.is_flat {
				for rp in active_preds {
					if !tape.col_cell_matches_pred(r.cur_slab, r.cur_flat_cols[rp.col_idx][r.row_in_rg], rp.pred, number_value) {
						matched = false
						break
					}
				}
			} else {
				for rp in active_preds {
					ls := &r.cur_streams[rp.leaf_idx]
					if ls.cursor >= len(ls.vals) || !tape.col_cell_matches_pred(r.cur_slab, ls.vals[ls.cursor], rp.pred, number_value) {
						matched = false
						break
					}
				}
			}
			if !matched {
				if !r.tree.is_flat {
					if serr := skip_nested_row_streams(r.cur_streams); serr != nil {
						r.err, r.at = serr, .Done
						return filled
					}
				}
				r.row_in_rg += 1
				r.index += 1
				if !r.tree.is_flat && r.row_in_rg == int(rg.num_rows) {
					if verr := verify_streams_consumed(r.cur_streams); verr != nil {
						r.err, r.at = verr, .Done
						return filled
					}
				}
				continue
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
				if ferr := build.finalize_pruned_row(&qdoc, ncols_total, r.demand_missing_buf[:], dups, balloc); ferr != nil {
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

	if r.rg_idx >= r.rg_end {
		r.at = .Done
	}
	return filled
}
