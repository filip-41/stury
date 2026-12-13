package parquet

import "core:strings"
import "stury:lib/core/tape"

// Fused columnar aggregation scan: decodes one RowGroup at a time (only the
// requested columns) and hands the decoded column arrays to `sink` as a
// `tape.Column_Batch`. Returns `handled=false` (before any sink call) when
// the request cannot be served fused — nested schema, duplicate columns,
// unresolved or date-typed columns — so the caller falls back to the generic
// per-row records path.

Agg_Sink_Proc :: tape.Agg_Sink_Proc
Agg_Scan_Stats :: tape.Agg_Scan_Stats

@(private, require_results)
agg_resolve_col :: proc(r: ^Records, want: string, ci: bool) -> int {
	root := &r.tree.nodes[r.tree.root]
	found := -1
	for cidx, ci2 in root.children {
		sn := &r.tree.nodes[cidx]
		if name_equals(sn.name, sn.name_invalid_utf8, want) {
			if found >= 0 {
				return -2 // ambiguous duplicate
			}
			found = ci2
		}
	}
	if found >= 0 || !ci {
		return found
	}
	for cidx, ci2 in root.children {
		sn := &r.tree.nodes[cidx]
		if sn.name_invalid_utf8 {
			continue
		}
		if strings.equal_fold(sn.name, want) {
			if found >= 0 {
				return -2
			}
			found = ci2
		}
	}
	return found
}


// `tape.Error` values are plain data (tags, offsets, static messages); copying
// through bytes breaks stack-provenance tracking for errors that flowed from
// allocator/sink arguments of the scan.
@(private = "file", require_results)
agg_error_detached :: #force_no_inline proc(e: tape.Error) -> tape.Error {
	buf := transmute([size_of(tape.Error)]u8)e
	return transmute(tape.Error)buf
}

agg_scan_rgs :: #force_no_inline proc(
	src: []u8,
	rg_lo, rg_hi: int,
	filter: ^Stat_Filter,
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
	r := records_open_range(src, rg_lo, rg_hi, filter, .Elements, spec, opts)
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
	if !r.tree.is_flat || r.has_dup_cols {
		return false, nil
	}
	f := &FORMATS[spec]
	if f.decode == nil {
		return false, nil
	}
	ncols_total := len(r.tree.leaves)
	resolved, rerr := make([]int, len(cols), allocator)
	if rerr != nil {
		return true, rerr
	}
	defer delete(resolved, allocator)
	keep_cols, kerr := make([]bool, ncols_total, allocator)
	if kerr != nil {
		return true, kerr
	}
	defer delete(keep_cols, allocator)
	for c, i in cols {
		ci := agg_resolve_col(&r, c.name, c.ci)
		if ci < 0 {
			return false, nil
		}
		// Dated, decimal and Int96 columns use specialized scalar spellings
		// the fused feed does not decode; the generic path handles them.
		if is_dated_col(r.tree.leaves[ci].elem) || is_decimal_col(r.tree.leaves[ci].elem) || r.tree.leaves[ci].elem.phys_type == .Int96 {
			return false, nil
		}
		resolved[i] = ci
		keep_cols[ci] = true
	}
	pred_buf: [MAX_PUSHED_PREDS]Resolved_Pred = ---
	n_preds := 0
	filter_rows := false
	if filter != nil && len(filter.preds) > 0 {
		always_false: bool
		n_preds, always_false = resolve_stat_preds(&r.tree, filter, r.has_dup_cols, pred_buf[:])
		// Every predicate must be served exactly; unresolved/dropped/missing
		// columns fall back to the generic path for correct strict semantics.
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
		// No columns to decode and no row mask: nothing for the fused
		// feed to count (COUNT(*) without WHERE keeps its other lanes).
		return false, nil
	}

	names, nerr := make([]string, len(cols), allocator)
	if nerr != nil {
		return true, nerr
	}
	defer delete(names, allocator)
	for ci, i in resolved {
		names[i] = r.tree.leaves[ci].elem.name
	}
	batch_cols, bcerr := make([][]tape.Node, len(cols), allocator)
	if bcerr != nil {
		return true, bcerr
	}
	defer delete(batch_cols, allocator)

	if scan_stats != nil {
		for rgi in r.rg_idx ..< r.rg_end {
			scan_stats.total_rows += u64(max(r.meta.row_groups[rgi].num_rows, 0))
		}
	}
	row_mask_buf: []bool
	defer delete(row_mask_buf, allocator)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate

	for r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		rg_rows := int(rg.num_rows)
		if n_preds > 0 && filter_rows && !resolved_rg_may_match(rg, &r.tree, active_preds, lax_utf8) {
			if scan_stats != nil {
				scan_stats.bytes_pruned += u64(max(rg.total_compressed_size, 0))
			}
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		if !records_load_rg(&r, r.rg_idx, false, keep_cols, false) {
			return true, agg_error_detached(r.err)
		}
		row_mask: []bool
		if filter_rows {
			if len(row_mask_buf) < rg_rows {
				new_mask, merr := make([]bool, rg_rows, allocator)
				if merr != nil {
					return true, merr
				}
				delete(row_mask_buf, allocator)
				row_mask_buf = new_mask
			}
			row_mask = row_mask_buf[:rg_rows]
			for row in 0 ..< rg_rows {
				matched := true
				for rp in active_preds {
					if !tape.col_cell_matches_pred(r.cur_slab, r.cur_flat_cols[rp.col_idx][row], rp.pred, number_value) {
						matched = false
						break
					}
				}
				row_mask[row] = matched
			}
		}
		for ci, i in resolved {
			batch_cols[i] = r.cur_flat_cols[ci]
		}
		batch := tape.Column_Batch{
			format   = f,
			src      = r.cur_slab,
			names    = names,
			cols     = batch_cols,
			row_mask = row_mask,
			nrows    = rg_rows,
		}
		cont := sink(sink_ctx, &batch)
		if !cont {
			return true, nil
		}
		r.rg_idx += 1
		r.row_in_rg = 0
	}
	return true, nil
}
