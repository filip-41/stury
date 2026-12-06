package arrow

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Streaming row-by-row `Records` reader over Apache Arrow IPC File & Stream.
// Decodes at most ONE `RecordBatch` into memory at a time, yielding row `tape.Document`s allocated
// in `r.block` (reused across batch calls, bounded peak memory).

Records :: struct {
	using records:      tape.Records,
	spec:               Spec,
	alloc:              runtime.Allocator,
	inited:             bool,
	info:               File_Info,
	col_offs:           []Col_Offsets,
	batch_idx:          int,
	row_in_batch:       int,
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
	for bd in r.cur_bdata {
		delete(bd.bufs, r.alloc)
	}
	delete(r.cur_bdata, r.alloc)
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
	_ = free_loaded_batch(r, false)
	free_retired_slabs(r)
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
	r.spec, r.loaded_batch = spec, -1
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
	info, err := parse_metadata(r.src, r.spec, allocator, tape.read_depth(r.opts), r.opts.budget)
	if err != nil {
		r.err, r.at = err, .Done
		return false
	}
	if uerr := check_fields_utf8(info.schema.fields, .Invalid_Utf8 in r.opts.tolerate, &r.schema_tolerated); uerr != nil {
		destroy_file_info(&info)
		r.err, r.at = uerr, .Done
		return false
	}
	if r.opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			destroy_file_info(&info)
			r.err, r.at = fault_at(dup_at, .Duplicate_Column), .Done
			return false
		}
	}
	if len(info.batches) > 0 {
		if rerr := reserve(&r.retired_slabs, len(info.batches)); rerr != nil {
			destroy_file_info(&info)
			r.err, r.at = rerr, .Done
			return false
		}
	}
	offs, oerr := compute_col_offsets(&info.schema, allocator)
	if oerr != nil {
		destroy_file_info(&info)
		r.err, r.at = oerr, .Done
		return false
	}
	r.info = info
	r.col_offs = offs
	r.batch_idx = 0
	r.row_in_batch = 0
	r.inited = true
	r.at = .Open
	return true
}

@(private)
records_load_batch :: proc(r: ^Records, bi: int, retire_prev: bool, keep_cols: []bool = nil, all_cols := true) -> bool {
	if r.loaded_batch == bi && keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		return true
	}
	if !free_loaded_batch(r, retire_prev) {
		return false
	}
	ncols := len(r.info.schema.fields)
	saved_keep: []bool
	saved_kept_indices: []int
	kept_n := ncols
	if !all_cols && len(keep_cols) > 0 {
		sk, skerr := alloc_slice(bool, len(keep_cols), r.alloc)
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
			ki, kierr := alloc_slice(int, kept_n, r.alloc)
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
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	steps := u64(0)
	backing, owns_src, bdata, names, err := prepare_batches(
		r.src, &r.info, r.col_offs, saved_keep, bi, bi + 1, r.opts.budget, r.alloc,
		check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = r.opts.dups, steps = &steps,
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

// Validates all rows across batches, recording any faulting record in `out` and counting every row in `r.index`.
@(require_results)
records_validate :: proc(r: ^Records, out: []tape.Record, allocator := context.allocator) -> int {
	if !records_ensure_init(r, allocator) {
		return 0
	}
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	steps := u64(0)
	scratch := make([dynamic]u8, allocator)
	defer delete(scratch)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	for r.batch_idx < len(r.info.batches) {
		rb := &r.info.batches[r.batch_idx]
		for &fld, ci in r.info.schema.fields {
			co := r.col_offs[ci]
			ni := co.node_lo
			bi := co.buf_lo
			if err := validate_field_data(r.src, rb, &fld, &ni, &bi, lax_utf8, r.opts.budget, &steps, 2, &scratch, allocator, &zdec, r.opts.dups); err != nil {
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

// Finds `path` inside each streamed row object (zero-copy for uncompressed batches).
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
	dups := tape.read_dups(f, r.opts.dups)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	filled := 0

	// Resolve column index once per `records_find` call when `path` starts with `tape.Name`.
	col_idx := -1
	is_name := false
	if len(path) > 0 {
		if cname, ok := path[0].(tape.Name); ok {
			is_name = true
			for &fld, ci in r.info.schema.fields {
				if field_name_equals(&fld, string(cname)) {
					col_idx = ci
					if dups == .First { break }
				}
			}
		}
	}

	validated_bi := -1
	bufs: []Buf_Span
	defer delete(bufs, allocator)
	bd: Batch_Data

	for filled < limit && r.batch_idx < len(r.info.batches) {
		rb := &r.info.batches[r.batch_idx]
		if r.row_in_batch >= int(rb.length) {
			r.batch_idx += 1
			r.row_in_batch = 0
			continue
		}
		if len(path) == 0 {
			out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
			answers[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length, kind = .Object, outcome = .Found}
			filled += 1
			r.row_in_batch += 1
			r.index += 1
			continue
		}
		if rb.compression != .None {
			r.err, r.at = fault_at(rb.body_offset, .Unsupported_Compression), .Done
			return filled
		}
		if !is_name {
			out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
			answers[filled] = {kind = .Object, outcome = .Wrong_Kind}
			filled += 1
			r.row_in_batch += 1
			r.index += 1
			continue
		}
		if col_idx < 0 {
			out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
			answers[filled] = {outcome = .Missing}
			filled += 1
			r.row_in_batch += 1
			r.index += 1
			continue
		}

		co := r.col_offs[col_idx]
		if validated_bi != r.batch_idx {
			// Map column buffers directly onto `r.src` (never a private slab) so `Span_Answer{lo, hi}` always indexes `r.src`.
			if len(bufs) < len(rb.buffers) {
				delete(bufs, allocator)
				nbufs, berr := alloc_slice(Buf_Span, len(rb.buffers), allocator)
				if berr != nil {
					r.err, r.at = berr, .Done
					return filled
				}
				bufs = nbufs
			}
			for k in co.buf_lo ..< co.buf_lo + co.buf_n {
				bdesc := rb.buffers[k]
				bufs[k] = {lo = rb.body_offset + u64(bdesc.offset), n = u64(bdesc.length)} if bdesc.length > 0 else {}
			}
			bd = Batch_Data{
				length      = rb.length,
				body_offset = rb.body_offset,
				compression = rb.compression,
				nodes       = rb.nodes,
				raw_bufs    = rb.buffers,
				bufs        = bufs[:len(rb.buffers)],
			}
			if verr := validate_prepared_field(
				r.src, &r.info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo,
				check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = r.opts.dups, budget = r.opts.budget, allocator = allocator,
			); verr != nil {
				r.err, r.at = verr, .Done
				return filled
			}
			bd.utf8_checked = !lax_utf8
			validated_bi = r.batch_idx
		}

		ans, ferr := find_in_field(r.src, &r.info.schema.fields[col_idx], &bd, co.node_lo, co.buf_lo, r.row_in_batch, path[1:], dups, lax_utf8)
		if ferr != nil {
			r.err, r.at = ferr, .Done
			return filled
		}
		out[filled] = {lo = rb.body_offset, hi = rb.body_offset + rb.body_length}
		answers[filled] = ans
		filled += 1
		r.row_in_batch += 1
		r.index += 1
	}

	if r.batch_idx >= len(r.info.batches) {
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
		aerr: tape.Error
		all_cols, aerr = analyze_row_demand(demand, &r.info.schema, keep_cols, &r.demand_missing_buf)
		if aerr != nil {
			r.err, r.at = aerr, .Done
			return 0
		}
	}

	for r.batch_idx < len(r.info.batches) && r.row_in_batch >= int(r.info.batches[r.batch_idx].length) {
		r.batch_idx += 1
		r.row_in_batch = 0
	}
	if r.batch_idx < len(r.info.batches) && r.loaded_batch == r.batch_idx && !keep_cols_covered(r.cur_keep_cols, keep_cols, all_cols) {
		if !records_load_batch(r, r.batch_idx, false, keep_cols, all_cols) {
			return 0
		}
	}

	dups := tape.read_dups(f, r.opts.dups)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	max_nodes := u64(r.opts.budget.nodes) if r.opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1

	if !r.info.schema.has_nested && demand != nil && !demand.deep && !demand.limited && !demand.facts && dups != .All && r.opts.budget.steps == 0 && is_fast_row_demand(demand) {
		return records_scan_fast_flat(r, f, demand, out[:limit], docs[:limit], keep_cols, all_cols, dups, lax_utf8, max_nodes, balloc)
	}

	max_depth := tape.read_depth(r.opts)
	filled := 0

	for filled < limit && r.batch_idx < len(r.info.batches) {
		rb := &r.info.batches[r.batch_idx]
		if r.row_in_batch >= int(rb.length) {
			r.batch_idx += 1
			r.row_in_batch = 0
			continue
		}
		// Retire previous batch's slab if this `records_scan` call already emitted rows pointing into it.
		if r.loaded_batch != r.batch_idx {
			if !records_load_batch(r, r.batch_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}

		row_doc, rerr := build_row_doc(r, f, r.row_in_batch, lax_utf8, max_nodes, max_depth, balloc)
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
			if r.cur_kept_count < ncols && len(qdoc.nodes) > 0 {
				if ferr := finalize_pruned_row_doc(&qdoc, ncols, r.demand_missing_buf[:], dups, balloc); ferr != nil {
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

	if r.batch_idx >= len(r.info.batches) {
		r.at = .Done
	}
	return filled
}
