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
	filter:        ^tape.Col_Filter, // optional borrowed pushdown filter (caller keeps alive)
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
	cur_row_mask:       []bool,        // optional RG row mask when loaded with `filter_rows`
	cur_streams:        []Leaf_Stream, // used when `!tree.is_flat`
	// Persistent demand scratch buffers reused across `records_scan` calls.
	demand_keep_buf:    [dynamic]bool,
	demand_missing_buf: [dynamic]string,
	row_mask_buf:       [dynamic]bool,
	pred_scratch_buf:   [dynamic]tape.Col_Pred,
	// Retired slabs kept alive until the next `records_scan` call (when one call spans RowGroups).
	retired_slabs:      [dynamic][]u8,
	// Reusable page decode scratch across RowGroups.
	page_scratch:       Parquet_Page_Scratch,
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
	r.cur_row_mask = nil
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
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	_ = free_loaded_rg(r, false)
	build.free_retired_slabs(&r.retired_slabs, r.alloc)
	delete(r.retired_slabs)
	delete(r.demand_keep_buf)
	delete(r.demand_missing_buf)
	delete(r.row_mask_buf)
	delete(r.pred_scratch_buf)
	destroy_parquet_page_scratch(&r.page_scratch)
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

// Opens a streaming row reader over RowGroups `[rg_lo, rg_hi)` (`rg_hi < 0` = all RowGroups) with an optional borrowed `tape.Col_Filter`.
records_open_range :: proc(
	src: []u8,
	rg_lo, rg_hi: int,
	filter: ^tape.Col_Filter = nil,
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
	rg_len :: proc "contextless" (rg: ^Row_Group) -> i64 { return rg.num_rows }
	return build.columnar_total_rows(r.meta.row_groups, r.rg_lo, r.rg_end, rg_len)
}

@(private = "file")
rg_byte_span :: #force_inline proc "contextless" (rg: ^Row_Group) -> tape.Record {
	lo := u64(max(rg.file_offset, 0))
	return {lo = lo, hi = lo + u64(max(rg.total_compressed_size, 0))}
}

@(private = "file")
advance_empty_rgs :: #force_inline proc "contextless" (r: ^Records) {
	for r.rg_idx < r.rg_end && r.row_in_rg >= int(r.meta.row_groups[r.rg_idx].num_rows) {
		r.rg_idx += 1
		r.row_in_rg = 0
	}
}

// Returns the number of RowGroups in `src` after running the same footer, schema UTF-8,
// schema tree, and duplicate-column checks as `records_scan`.
@(require_results)
row_group_count :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (count: int, err: tape.Error) {
	if u8(spec) > u8(max(Spec)) { return 0, tape.Bad_Option{"spec"} }
	if e := tape.options_refused(&FORMATS[spec], opts); e != nil { return 0, e }
	if opts.pieces != nil { return 0, tape.Bad_Option{"pieces"} }
	meta, tree, _, _, _ := open_validated_meta(src, opts, tape.read_depth(opts), allocator, footer_flags = {.Skip_RGs}) or_return
	defer destroy_file_meta(&meta)
	defer destroy_schema_tree(&tree)
	return meta.rg_count, nil
}

// Counts total rows from Parquet footer metadata after running the same footer, schema UTF-8,
// schema tree, and duplicate-column checks as `records_scan`.
@(require_results)
count_rows :: proc(src: []u8, spec := Spec.Parquet, opts := Options{}, allocator := context.allocator) -> (count: u64, err: tape.Error) {
	if u8(spec) > u8(max(Spec)) { return 0, tape.Bad_Option{"spec"} }
	if e := tape.options_refused(&FORMATS[spec], opts); e != nil { return 0, e }
	if opts.pieces != nil { return 0, tape.Bad_Option{"pieces"} }
	meta, tree, _, _, _ := open_validated_meta(src, opts, tape.read_depth(opts), allocator, footer_flags = {.Skip_RGs}) or_return
	defer destroy_file_meta(&meta)
	defer destroy_schema_tree(&tree)
	return u64(meta.num_rows), nil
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
	r.row_mask_buf.allocator = allocator
	r.pred_scratch_buf.allocator = allocator
	init_parquet_page_scratch(&r.page_scratch, allocator)
	fflags := Footer_Flags{.Stats} if r.filter != nil else Footer_Flags{}
	meta, tree, schema_tol, has_dup, _, oerr := open_validated_meta(r.src, r.opts, tape.read_depth(r.opts), allocator, footer_flags = fflags)
	if oerr != nil {
		r.err, r.at = oerr, .Done
		return false
	}
	r.schema_tolerated = schema_tol
	r.has_dup_cols = has_dup
	end_rg := len(meta.row_groups) if r.rg_end < 0 else clamp(r.rg_end, 0, len(meta.row_groups))
	start_rg := clamp(r.rg_idx, 0, end_rg)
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
		rec := rg_byte_span(rg)
		out[0] = {lo = rec.lo, hi = rec.hi, err = err}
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
	nodes_tmp := make([dynamic]tape.Node, allocator)
	defer delete(nodes_tmp)
	counts_tmp := make([dynamic]tape.Child_Count, allocator)
	defer delete(counts_tmp)
	dup_spill := make([dynamic]build.Dup_Slot, allocator)
	defer delete(dup_spill)
	check_map_dups := r.opts.dups == .Refuse && tree_has_str_map(&r.tree)
	max_nodes := tape.node_limit(r.opts)
	max_depth := tape.read_depth(r.opts)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	for r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		rem_rows := max(int(rg.num_rows) - r.row_in_rg, 0)
		if r.tree.is_flat {
			if _, _, nerr := build.check_flat_nodes(rg.num_rows, 1 + u64(len(r.tree.leaves)), r.opts.budget); nerr != nil {
				return record_rg_error(r, rg, out, nerr)
			}
			if serr := tape.step_charge(&r.steps, r.opts.budget.steps); serr != nil {
				return record_rg_error(r, rg, out, serr)
			}
			nrows := int(rg.num_rows)
			reset_parquet_page_scratch(&r.page_scratch)
			tolerated := r.schema_tolerated
			for &lf, ci in r.tree.leaves {
				cc := &rg.columns[ci]
				if verr := check_flat_chunk_num_values(cc, nrows); verr != nil {
					return record_rg_error(r, rg, out, verr)
				}
				clear(&r.page_scratch.slab)
				if derr := decode_chunk_pages(
					r.src, lf.elem, cc, lf.max_def, lf.max_rep, nrows,
					&r.page_scratch.slab, nil, nil, nil, lax_utf8, &tolerated, r.opts.budget, &r.steps, &r.page_scratch, allocator,
				); derr != nil {
					return record_rg_error(r, rg, out, derr)
				}
			}
		} else {
			if !records_load_rg(r, r.rg_idx, false) {
				return record_rg_error(r, rg, out, r.err)
			}
			if verr := validate_nested_rg_streams(
				&r.tree, r.cur_names, r.cur_streams, rem_rows, r.cur_slab,
				max_nodes, max_depth, &r.steps, r.opts.budget.steps, check_map_dups, r.opts.budget, r.opts.seed,
				&nodes_tmp, &counts_tmp, &dup_spill,
			); verr != nil {
				return record_rg_error(r, rg, out, verr)
			}
		}
		r.index += u64(rem_rows)
		r.rg_idx += 1
		r.row_in_rg = 0
	}
	r.at = .Done
	return 0
}

// Reads the next row record boundaries of `r` into `out`.
@(require_results)
records_next :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	limit := len(out)
	if limit == 0 {
		return 0
	}
	filled := 0
	for filled < limit && r.rg_idx < r.rg_end {
		advance_empty_rgs(r)
		if r.rg_idx >= r.rg_end { break }
		rg := &r.meta.row_groups[r.rg_idx]
		out[filled] = rg_byte_span(rg)
		filled += 1
		r.row_in_rg += 1
		r.index += 1
	}
	if r.rg_idx >= r.rg_end {
		r.at = .Done
	}
	return filled
}

@(private, require_results)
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
	build.free_retired_slabs(&r.retired_slabs, r.alloc)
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
		if build.all_bools_true(keep_cols) {
			all_cols = true
		}
	}

	advance_empty_rgs(r)
	if r.rg_idx < r.rg_end && r.loaded_rg == r.rg_idx && !build.keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		if !records_load_rg(r, r.rg_idx, false, keep_cols, all_cols) {
			return 0
		}
	}

	dups := tape.read_dups(f, r.opts.dups)
	max_nodes := tape.node_limit(r.opts)
	max_depth := tape.read_depth(r.opts)
	filled := 0

	if demand != nil && r.tree.is_flat && !r.has_dup_cols && r.opts.budget.steps == 0 && can_fast_project_flat_row(demand, ncols_total) {
		if n_preds == 0 {
			return records_scan_flat_fast(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc)
		}
		return records_scan_flat_fast_filtered(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc, active_preds, filter_rows)
	}

	for filled < limit && r.rg_idx < r.rg_end {
		advance_empty_rgs(r)
		if r.rg_idx >= r.rg_end { break }
		rg := &r.meta.row_groups[r.rg_idx]
		if r.row_in_rg == 0 && n_preds > 0 && !resolved_rg_may_match(rg, &r.tree, active_preds, .Invalid_Utf8 in r.opts.tolerate, r.meta.column_orders) {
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
				if r.cur_row_mask != nil {
					matched = r.cur_row_mask[r.row_in_rg]
				} else {
					for rp in active_preds {
						if !tape.col_cell_matches_pred(r.cur_slab, r.cur_flat_cols[rp.col_idx][r.row_in_rg], rp.pred, tape.binary_number_value) {
							matched = false
							break
						}
					}
				}
			} else {
				for rp in active_preds {
					ls := &r.cur_streams[rp.leaf_idx]
					if ls.cursor >= len(ls.vals) || !tape.col_cell_matches_pred(r.cur_slab, ls.vals[ls.cursor], rp.pred, tape.binary_number_value) {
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
				if ferr := build.finalize_pruned_row(&qdoc, ncols_total, r.demand_missing_buf[:], balloc); ferr != nil {
					r.err, r.at = ferr, .Done
					return filled
				}
			}
			docs[filled] = qdoc
		} else {
			docs[filled] = row_doc
		}
		out[filled] = rg_byte_span(rg)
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
