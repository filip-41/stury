package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming row-by-row `Records` reader over Apache Arrow IPC File & Stream.
// Decodes at most one `RecordBatch` into memory at a time, yielding row `tape.Document`s allocated
// in `r.block` (reused across batch calls, bounded peak memory).

Records :: struct {
	using records:      tape.Records,
	spec:               Spec,
	alloc:              runtime.Allocator,
	inited:             bool,
	dups_checked:       bool,
	has_dup_cols:       bool,
	meta_mem:           u64,
	steps:              u64,
	info:               File_Info,
	col_offs:           []Col_Offsets,
	batch_lo:           int,
	batch_idx:          int,
	batch_end:          int,         // exclusive upper RecordBatch bound (-1 = all batches)
	row_in_batch:       int,
	filter:             ^tape.Col_Filter, // optional borrowed pushdown filter (caller keeps alive)
	// Currently loaded single RecordBatch state (valid while iterating rows within `loaded_batch`).
	loaded_batch:       int,
	cur_backing:        []u8,
	cur_owns_src:       bool,
	cur_bdata:          []Batch_Data,
	cur_names:          []Buf_Span,
	cur_keep_cols:      []bool, // nil when all top-level columns are loaded for `loaded_batch`
	cur_kept_count:     int,    // number of loaded top-level columns in `loaded_batch`
	cur_kept_indices:   []int,  // ascending kept top-level column indices when pruned
	schema_tolerated:   bool,
	// Persistent demand scratch buffers reused across `records_scan` calls.
	demand_keep_buf:    [dynamic]bool,
	demand_missing_buf: [dynamic]string,
	// Retired slabs kept alive until the next `records_scan` call (when a single `records_scan` call spans batches).
	retired_slabs:      [dynamic][]u8,
}

#assert(offset_of(Records, records) == 0)

@(private = "file")
free_loaded_batch :: proc(r: ^Records, retire_slab: bool) -> bool {
	if r.loaded_batch < 0 {
		return true
	}
	destroy_bdata(r.cur_bdata, r.alloc)
	delete(r.cur_names, r.alloc)
	r.cur_bdata = nil
	r.cur_names = nil
	delete(r.cur_keep_cols, r.alloc)
	r.cur_keep_cols = nil
	delete(r.cur_kept_indices, r.alloc)
	r.cur_kept_indices = nil
	r.cur_kept_count = 0
	ok := true
	if r.cur_owns_src && raw_data(r.cur_backing) != nil {
		if retire_slab {
			if _, aerr := append(&r.retired_slabs, r.cur_backing); aerr != nil {
				// Keep `r.cur_backing` attached to `r` so docs already filled in this batch remain valid until `records_release`.
				r.err, r.at = aerr, .Done
				return false
			}
		} else {
			free(raw_data(r.cur_backing), r.alloc)
		}
	}
	r.cur_backing = nil
	r.cur_owns_src = false
	r.loaded_batch = -1
	return ok
}

@(private = "file")
records_release :: proc(base: ^tape.Records) {
	r := container_of(base, Records, "records")
	_ = free_loaded_batch(r, false)
	build.free_retired_slabs(&r.retired_slabs, r.alloc)
	delete(r.retired_slabs)
	delete(r.demand_keep_buf)
	delete(r.demand_missing_buf)
	delete(r.col_offs, r.alloc)
	destroy_file_info(&r.info)
	r.col_offs = nil
	r.inited = false
}

// Opens a streaming row reader over an Arrow IPC File or Stream.
// Accepts `.Elements`, `.Lines`, or `.Concatenated` framing (with empty `path`).
records_open :: proc(src: []u8, framing := tape.Framing.Elements, spec := Spec.File, opts := Options{}, path: []tape.Step = nil) -> (r: Records) {
	r.spec, r.loaded_batch, r.batch_end = spec, -1, -1
	if build.records_init_common(&r.records, src, framing, u8(spec), u8(max(Spec)), as(spec), opts, path, {.Elements, .Lines, .Concatenated}, {}, records_release) && len(path) > 0 {
		r.err, r.at = tape.Bad_Option{"path"}, .Done
	}
	return r
}

// Opens a streaming row reader over RecordBatches `[b_lo, b_hi)` (`b_hi < 0` = all batches) with an optional borrowed `tape.Col_Filter`.
records_open_range :: proc(
	src: []u8,
	b_lo, b_hi: int,
	filter: ^tape.Col_Filter = nil,
	framing := tape.Framing.Elements,
	spec := Spec.File,
	opts := Options{},
) -> (r: Records) {
	r = records_open(src, framing, spec, opts)
	r.batch_lo = max(b_lo, 0)
	r.batch_idx = max(b_lo, 0)
	r.batch_end = b_hi
	r.filter = filter
	return r
}

// Total logical rows across the configured RecordBatch range `[batch_lo, batch_end)`.
records_total_rows :: proc "contextless" (r: ^Records) -> u64 {
	if r == nil || !r.inited {
		return 0
	}
	batch_len :: proc "contextless" (rb: ^Record_Batch_Meta) -> i64 { return rb.length }
	return build.columnar_total_rows(r.info.batches, r.batch_lo, r.batch_end, batch_len)
}

// Returns the number of RecordBatches in `src` after running the same schema UTF-8 and duplicate-column checks as `records_scan`.
@(require_results)
batch_count :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> (count: int, err: tape.Error) {
	_, info := open_meta(src, spec, opts, allocator) or_return
	defer destroy_file_info(&info)
	return len(info.batches), nil
}

// Counts total rows from Arrow IPC File/Stream metadata after running the same schema UTF-8
// and duplicate-column checks as `records_scan`.
@(require_results)
count_rows :: proc(src: []u8, spec := Spec.File, opts := Options{}, allocator := context.allocator) -> (count: u64, err: tape.Error) {
	_, info := open_meta(src, spec, opts, allocator) or_return
	defer destroy_file_info(&info)
	return u64(info.num_rows), nil
}

@(private)
records_ensure_dups :: proc(r: ^Records) -> bool {
	if r.dups_checked {
		return true
	}
	dup_at, has_dup, derr := find_duplicate_column(&r.info.schema, r.opts.budget, &r.steps, r.opts.seed, r.alloc)
	if derr != nil {
		r.err, r.at = derr, .Done
		return false
	}
	r.has_dup_cols = has_dup
	r.dups_checked = true
	if r.opts.dups == .Refuse && has_dup {
		r.err, r.at = fault_at(dup_at, .Duplicate_Column), .Done
		return false
	}
	return true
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
	want_dups := r.opts.dups == .Refuse || r.opts.dups == .Group || r.filter != nil
	dup_out: ^bool = &r.has_dup_cols if want_dups else nil
	_, info, err := open_meta(r.src, r.spec, r.opts, allocator, tolerated = &r.schema_tolerated, mem_used_out = &r.meta_mem, steps = &r.steps, has_dup_out = dup_out)
	if err != nil {
		r.err, r.at = err, .Done
		return false
	}
	r.dups_checked = want_dups
	end_b := len(info.batches) if r.batch_end < 0 else clamp(r.batch_end, 0, len(info.batches))
	start_b := clamp(r.batch_idx, 0, end_b)
	if cerr := tape.charge_meta_mem(&r.meta_mem, u64(len(info.schema.fields)) * size_of(Col_Offsets), r.opts.budget, 0); cerr != nil {
		destroy_file_info(&info)
		r.err, r.at = cerr, .Done
		return false
	}
	offs, oerr := compute_col_offsets(&info.schema, allocator)
	if oerr != nil {
		destroy_file_info(&info)
		r.err, r.at = oerr, .Done
		return false
	}
	r.info = info
	r.col_offs = offs
	r.batch_idx = start_b
	r.batch_end = end_b
	r.row_in_batch = 0
	r.inited = true
	if r.batch_idx >= r.batch_end {
		r.at = .Done
		return false
	}
	r.at = .Open
	return true
}

@(private)
records_load_batch :: proc(r: ^Records, bi: int, retire_prev: bool, keep_cols: []bool = nil, all_cols := true) -> bool {
	if r.loaded_batch == bi && build.keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		return true
	}
	if !free_loaded_batch(r, retire_prev) {
		return false
	}
	ncols := len(r.info.schema.fields)
	saved_keep, saved_kept_indices, kept_n, skerr := build.save_keep_cols(keep_cols, all_cols, ncols, r.alloc)
	if skerr != nil {
		r.err, r.at = skerr, .Done
		return false
	}
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	backing, owns_src, bdata, names, err := prepare_batches(
		r.src, &r.info, r.col_offs, saved_keep, bi, bi + 1, r.opts.budget, r.alloc,
		check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = r.opts.dups, steps = &r.steps,
	)
	if err != nil {
		delete(saved_keep, r.alloc)
		delete(saved_kept_indices, r.alloc)
		r.err, r.at = err, .Done
		return false
	}
	r.cur_backing = backing
	r.cur_owns_src = owns_src
	r.cur_bdata = bdata
	r.cur_names = names
	r.cur_keep_cols = saved_keep
	r.cur_kept_count = kept_n
	r.cur_kept_indices = saved_kept_indices
	r.loaded_batch = bi
	return true
}

// Advances `r` past any finished batches; returns false when no more rows remain.
@(private, require_results)
records_advance_batch :: #force_inline proc "contextless" (r: ^Records) -> bool {
	for r.batch_idx < r.batch_end && r.row_in_batch >= int(r.info.batches[r.batch_idx].length) {
		r.batch_idx += 1
		r.row_in_batch = 0
	}
	return r.batch_idx < r.batch_end
}

// Validates all rows across batches, recording any faulting record in `out` and counting every row in `r.index`.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if r.at == .Done {
		return 0
	}
	has_batches := records_ensure_init(r, allocator)
	if !has_batches && (r.err != nil || !r.inited || len(r.info.dicts) == 0) {
		return 0
	}
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	tmp := make([dynamic]u8, allocator)
	defer delete(tmp)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	dict_slab: [dynamic]u8
	dict_slab.allocator = allocator
	defer delete(dict_slab)
	pdicts: []Prepared_Dict
	defer destroy_prepared_dicts(pdicts, allocator)
	if len(r.info.dicts) > 0 {
		derr: tape.Error
		pdicts, derr = prepare_dicts(r.src, &r.info, &dict_slab, &tmp, &zdec, r.opts.budget, tape.effective_decomp_limit(r.opts.budget), allocator, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = r.opts.dups, steps = &r.steps, seed = r.opts.seed)
		if derr != nil {
			r.err, r.at = derr, .Done
			if len(out) > 0 {
				out[0] = {err = derr}
				return 1
			}
			return 0
		}
	}

	for r.batch_idx < r.batch_end {
		rb := &r.info.batches[r.batch_idx]
		for &fld, ci in r.info.schema.fields {
			if err := validate_field_data(r.src, rb, &fld, r.col_offs[ci], lax_utf8, r.opts.budget, &r.steps, &scratch, &tmp, allocator, &zdec, r.opts.dups, r.opts.seed, pdicts, dict_slab[:]); err != nil {
				r.err, r.at = err, .Done
				if len(out) > 0 {
					out[0] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length, err = err}
					return 1
				}
				return 0
			}
		}
		r.index += u64(rb.length)
		r.batch_idx += 1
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
	for filled < limit && records_advance_batch(r) {
		rb := &r.info.batches[r.batch_idx]
		out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
		filled += 1
		r.row_in_batch += 1
		r.index += 1
	}
	if r.batch_idx >= r.batch_end {
		r.at = .Done
	}
	return filled
}

// Streams row `tape.Document`s into `docs` (allocated inside `r.block`, valid until the next call or `tape.destroy_records`).
// Retired slabs from the prior call are freed at entry even if this call returns 0.
// When `demand` is non-nil, projects each row document through `demand` via `build.query`.
@(require_results)
records_scan :: proc(r: ^Records, demand: ^tape.Demand, out: []tape.Record, docs: []tape.Document, read := tape.Read_Options{}, allocator := context.allocator) -> int {
	_ = read
	if r.at == .Done {
		return 0
	}
	if !records_ensure_init(r, allocator) {
		if r.err == nil && r.inited && len(r.info.dicts) > 0 {
			lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
			tmp := make([dynamic]u8, allocator)
			defer delete(tmp)
			zdec: zstd.Decoder
			defer zstd.decoder_destroy(&zdec)
			dict_slab: [dynamic]u8
			dict_slab.allocator = allocator
			defer delete(dict_slab)
			pdicts, derr := prepare_dicts(r.src, &r.info, &dict_slab, &tmp, &zdec, r.opts.budget, tape.effective_decomp_limit(r.opts.budget), allocator, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = r.opts.dups, steps = &r.steps, seed = r.opts.seed)
			destroy_prepared_dicts(pdicts, allocator)
			if derr != nil {
				r.err = derr
			}
		}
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
	r.block.chunk_cap = u32(max(r.opts.budget.memory / 4, u64(1024))) if (r.opts.budget.memory > 0 && r.opts.budget.memory < 64 * 1024) else 0
	balloc := tape.record_block_batch(&r.block, allocator)
	batch_mem := r.meta_mem

	ncols := len(r.info.schema.fields)
	keep_cols: []bool
	all_cols := true
	clear(&r.demand_missing_buf)
	defer clear(&r.demand_missing_buf)
	if demand != nil && ncols > 0 {
		if len(r.demand_keep_buf) < ncols {
			if rerr := resize(&r.demand_keep_buf, ncols); rerr != nil {
				r.err, r.at = rerr, .Done
				return 0
			}
		}
		keep_cols = r.demand_keep_buf[:ncols]
		runtime.mem_zero(raw_data(keep_cols), ncols * size_of(bool))
		col_bad :: #force_inline proc "contextless" (s: ^Schema, ci: int) -> bool { return s.fields[ci].name_invalid_utf8 }
		col_eq :: #force_inline proc "contextless" (s: ^Schema, ci: int, name: string) -> bool { return field_name_equals(&s.fields[ci], name) }
		aerr: tape.Error
		all_cols, aerr = build.analyze_row_demand(demand, &r.info.schema, keep_cols, &r.demand_missing_buf, col_bad, col_eq)
		if aerr != nil {
			r.err, r.at = aerr, .Done
			return 0
		}
	}

	pred_buf: [tape.MAX_PUSHED_PREDS]Resolved_Col_Pred = ---
	n_preds := 0
	filter_rows := false
	if r.filter != nil && len(r.filter.preds) > 0 {
		always_false: bool
		n_preds, always_false = resolve_col_preds(&r.info.schema, r.filter, r.has_dup_cols, pred_buf[:])
		if always_false {
			r.batch_idx = r.batch_end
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
		all_cols = build.all_bools_true(keep_cols)
	}

	if records_advance_batch(r) && r.loaded_batch == r.batch_idx && !build.keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		if !records_load_batch(r, r.batch_idx, false, keep_cols, all_cols) {
			return 0
		}
	}

	dups := tape.read_dups(f, r.opts.dups)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	max_nodes := tape.node_limit(r.opts)

	if !r.info.schema.has_nested && demand != nil && !demand.deep && !demand.limited && !demand.facts && !r.has_dup_cols && r.opts.budget.steps == 0 && tape.demand_is_flat_row_fields(demand, 0) {
		return records_scan_fast_flat(r, f, demand, out[:limit], docs[:limit], keep_cols, all_cols, dups, lax_utf8, max_nodes, balloc, &batch_mem, active_preds, filter_rows)
	}

	max_depth := tape.read_depth(r.opts)
	filled := 0

	for filled < limit && records_advance_batch(r) {
		rb := &r.info.batches[r.batch_idx]
		// Retire previous batch's slab if this `records_scan` call already emitted rows pointing into it.
		if r.loaded_batch != r.batch_idx {
			if !records_load_batch(r, r.batch_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}

		if filter_rows {
			matched := true
			bd := &r.cur_bdata[0]
			for rp in active_preds {
				ci := rp.col_idx
				fld := &r.info.schema.fields[ci]
				if rp.pred.op == .Is_Null || rp.pred.op == .Is_Not_Null {
					if !fld.has_dict {
						is_null := fld.kind == .Null || !bit_is_valid(r.cur_backing, bd.bufs[r.col_offs[ci].buf_lo], r.row_in_batch)
						matched = is_null if rp.pred.op == .Is_Null else !is_null
						if !matched { break }
						continue
					}
					if fld.kind == .List || fld.kind == .Large_List || fld.kind == .Fixed_Size_List || fld.kind == .Struct || fld.kind == .Map {
						is_null := !bit_is_valid(r.cur_backing, bd.bufs[r.col_offs[ci].buf_lo], r.row_in_batch)
						if !is_null {
							didx, iok := read_dict_index(r.cur_backing, fld, bd.bufs[r.col_offs[ci].buf_lo + 1], r.row_in_batch)
							pd, dok := find_prepared_dict(bd.dicts, fld.dict_id)
							if !iok || !dok || didx < 0 || didx >= pd.bd.length {
								r.err, r.at = fault_at(batch_buf_src_off(bd, r.col_offs[ci].buf_lo + 1), .Bad_Batch), .Done
								return filled
							}
							is_null = !bit_is_valid(r.cur_backing, pd.bd.bufs[0], int(didx))
						}
						matched = is_null if rp.pred.op == .Is_Null else !is_null
						if !matched { break }
						continue
					}
				}
				cell, _, cerr := scalar_node_for_cell(r.cur_backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, r.row_in_batch, lax_utf8)
				if cerr != nil {
					r.err, r.at = cerr, .Done
					return filled
				}
				if !tape.col_cell_matches_pred(r.cur_backing, cell, rp.pred, tape.binary_number_value) {
					matched = false
					break
				}
			}
			if !matched {
				r.row_in_batch += 1
				r.index += 1
				continue
			}
		}

		row_doc, rerr := build_row_doc(r, f, r.row_in_batch, lax_utf8, max_nodes, max_depth, &batch_mem, balloc)
		if rerr != nil {
			r.err, r.at = rerr, .Done
			return filled
		}

		if demand != nil {
			qopts := r.opts
			if r.opts.budget.steps > 0 {
				if r.steps >= r.opts.budget.steps {
					r.err, r.at = tape.Exceeded{at = 0, kind = .Steps}, .Done
					return filled
				}
				qopts.budget.steps = r.opts.budget.steps - r.steps
			}
			qdoc, qerr := build.query(tape.Reader{doc = &row_doc}, demand, qopts, balloc)
			if qerr != nil {
				r.err, r.at = qerr, .Done
				return filled
			}
			if r.cur_kept_count < ncols && len(qdoc.nodes) > 0 {
				if ferr := build.finalize_pruned_row(&qdoc, ncols, r.demand_missing_buf[:], balloc); ferr != nil {
					r.err, r.at = ferr, .Done
					return filled
				}
			}
			docs[filled] = qdoc
		} else {
			docs[filled] = row_doc
		}
		out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
		filled += 1
		r.row_in_batch += 1
		r.index += 1
	}

	if r.batch_idx >= r.batch_end {
		r.at = .Done
	}
	return filled
}
