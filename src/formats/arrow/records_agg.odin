package arrow

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Fused column-batch aggregation scan over RecordBatches, mirroring
// `parquet.agg_scan_rgs`: decodes only the requested columns (plus predicate
// columns) directly by resolved schema index and hands each chunk to `sink`
// as a `tape.Column_Batch`. Returns `handled=false` (before any sink call)
// when the request cannot be served fused.

Agg_Sink_Proc :: tape.Agg_Sink_Proc
Agg_Scan_Stats :: tape.Agg_Scan_Stats

@(private = "file")
AGG_CHUNK_ROWS :: 65536

@(private, require_results)
agg_error_detached :: #force_no_inline proc(e: tape.Error) -> tape.Error {
	buf := transmute([size_of(tape.Error)]u8)e
	return transmute(tape.Error)buf
}

@(private, require_results)
agg_resolve_field :: proc(r: ^Records, want: string, ci: bool) -> int {
	found := -1
	for &fld, ci2 in r.info.schema.fields {
		if field_name_equals(&fld, want) {
			if found >= 0 {
				return -2
			}
			found = ci2
		}
	}
	if found >= 0 || !ci {
		return found
	}
	for &fld, ci2 in r.info.schema.fields {
		if fld.name_invalid_utf8 {
			continue
		}
		if strings.equal_fold(fld.name, want) {
			if found >= 0 {
				return -2
			}
			found = ci2
		}
	}
	return found
}

@(private, require_results)
agg_field_excluded :: proc(fld: ^Field) -> bool {
	#partial switch fld.kind {
	case .Date, .Time, .Timestamp, .Decimal, .Interval, .Duration:
		return true
	case:
		return false
	}
}

agg_scan_batches :: #force_no_inline proc(
	src: []u8,
	b_lo, b_hi: int,
	filter: ^Col_Filter,
	spec: Spec,
	opts: Options,
	cols: []tape.Batch_Col,
	sink: Agg_Sink_Proc,
	sink_ctx: rawptr,
	allocator := context.allocator,
	scan_stats: ^Agg_Scan_Stats = nil,
) -> (handled: bool, err: tape.Error) {
	if sink == nil {
		return false, nil
	}
	r := records_open_range(src, b_lo, b_hi, nil, .Elements, spec, opts)
	defer tape.destroy_records(&r)
	if !records_ensure_init(&r, allocator) {
		if r.err != nil {
			if _, is_bad_opt := r.err.(tape.Bad_Option); is_bad_opt {
				return false, nil
			}
			return true, agg_error_detached(r.err)
		}
		return true, nil
	}
	if r.info.schema.has_nested || r.has_dup_cols || r.opts.budget.steps != 0 || .Invalid_Utf8 in r.opts.tolerate {
		return false, nil
	}
	f := &FORMATS[spec]
	ncols_schema := len(r.info.schema.fields)
	resolved, rerr := make([]int, len(cols), allocator)
	if rerr != nil {
		return true, rerr
	}
	defer delete(resolved, allocator)
	keep_cols, kerr := make([]bool, ncols_schema, allocator)
	if kerr != nil {
		return true, kerr
	}
	defer delete(keep_cols, allocator)
	for c, i in cols {
		ci := agg_resolve_field(&r, c.name, c.ci)
		if ci < 0 || agg_field_excluded(&r.info.schema.fields[ci]) {
			return false, nil
		}
		resolved[i] = ci
		keep_cols[ci] = true
	}
	pred_buf: [MAX_PUSHED_PREDS]Resolved_Col_Pred = ---
	n_preds := 0
	filter_rows := false
	if filter != nil && len(filter.preds) > 0 {
		always_false: bool
		n_preds, always_false = resolve_col_preds(&r.info.schema, filter, r.has_dup_cols, pred_buf[:])
		if always_false || n_preds != len(filter.preds) {
			return false, nil
		}
		filter_rows = n_preds > 0 && filter.filter_rows
		if filter_rows {
			for rp in pred_buf[:n_preds] {
				keep_cols[rp.col_idx] = true
			}
		}
	}
	active_preds := pred_buf[:n_preds]
	if len(cols) == 0 && !filter_rows {
		return false, nil
	}

	max_batch_rows := i64(0)
	for bi in r.batch_idx ..< r.batch_end {
		if r.info.batches[bi].length > max_batch_rows {
			max_batch_rows = r.info.batches[bi].length
		}
	}
	if max_batch_rows <= 0 {
		return true, nil
	}
	chunk_rows := int(min(max_batch_rows, i64(AGG_CHUNK_ROWS)))

	nf := 0
	all_cols := true
	for k in keep_cols {
		if k {
			nf += 1
		} else {
			all_cols = false
		}
	}
	col_slot, cserr := make([]int, ncols_schema, allocator)
	if cserr != nil {
		return true, cserr
	}
	defer delete(col_slot, allocator)
	decode_ci, dcerr := make([]int, nf, allocator)
	if dcerr != nil {
		return true, dcerr
	}
	defer delete(decode_ci, allocator)
	slot := 0
	for k, ci in keep_cols {
		if k {
			col_slot[ci] = slot
			decode_ci[slot] = ci
			slot += 1
		} else {
			col_slot[ci] = -1
		}
	}

	names, nerr := make([]string, len(cols), allocator)
	if nerr != nil {
		return true, nerr
	}
	defer delete(names, allocator)
	for ci, i in resolved {
		names[i] = r.info.schema.fields[ci].name
	}
	node_pool, perr := make([]tape.Node, nf * chunk_rows, allocator)
	if perr != nil {
		return true, perr
	}
	defer delete(node_pool, allocator)
	batch_cols, bcerr := make([][]tape.Node, len(cols), allocator)
	if bcerr != nil {
		return true, bcerr
	}
	defer delete(batch_cols, allocator)
	row_mask_buf: []bool
	if filter_rows {
		merr: runtime.Allocator_Error
		row_mask_buf, merr = make([]bool, chunk_rows, allocator)
		if merr != nil {
			return true, merr
		}
	}
	defer delete(row_mask_buf, allocator)

	for r.batch_idx < r.batch_end {
		rb := &r.info.batches[r.batch_idx]
		rb_len := int(rb.length)
		if r.row_in_batch >= rb_len {
			r.batch_idx += 1
			r.row_in_batch = 0
			continue
		}
		if r.loaded_batch != r.batch_idx {
			if !records_load_batch(&r, r.batch_idx, false, keep_cols, all_cols) {
				return true, agg_error_detached(r.err)
			}
		}
		backing := r.cur_backing
		bd := &r.cur_bdata[0]
		for r.row_in_batch < rb_len {
			r_lo := r.row_in_batch
			take := min(chunk_rows, rb_len - r_lo)
			r_hi := r_lo + take
			for ci, s in decode_ci {
				fld := &r.info.schema.fields[ci]
				co := r.col_offs[ci]
				if _, serr := fill_flat_column(backing, fld, bd, co.node_lo, co.buf_lo, r_lo, r_hi, raw_data(node_pool)[s * chunk_rows:], 1, false); serr != nil {
					return true, agg_error_detached(serr)
				}
			}
			row_mask: []bool
			if filter_rows {
				row_mask = row_mask_buf[:take]
				for row in 0 ..< take {
					matched := true
					for rp in active_preds {
						cell := node_pool[col_slot[rp.col_idx] * chunk_rows + row]
						if !tape.col_cell_matches_pred(backing, cell, rp.pred, number_value) {
							matched = false
							break
						}
					}
					row_mask[row] = matched
				}
			}
			for ci, i in resolved {
				batch_cols[i] = node_pool[col_slot[ci] * chunk_rows:][:take]
			}
			batch := tape.Column_Batch{
				format   = f,
				src      = backing,
				names    = names,
				cols     = batch_cols,
				row_mask = row_mask,
				nrows    = take,
			}
			if scan_stats != nil {
				scan_stats.total_rows += u64(take)
			}
			r.row_in_batch = r_hi
			r.index += u64(take)
			if !sink(sink_ctx, &batch) {
				return true, nil
			}
		}
		r.batch_idx += 1
		r.row_in_batch = 0
	}
	return true, nil
}
