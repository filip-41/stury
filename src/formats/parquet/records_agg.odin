package parquet

import "base:runtime"
import "core:strings"
import "stury:lib/base/zstd"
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

@(private = "file", require_results)
agg_decode_rg_col :: proc(
	r: ^Records,
	rg: ^Row_Group,
	ci, rg_rows: int,
	projected: bool,
	col_preds: []tape.Col_Pred,
	row_mask: []bool,
	rmask_active, skip_masked_nodes, lax_utf8: bool,
	slab: ^[dynamic]u8,
	col_nodes_bufs: [][dynamic]tape.Node,
	col_ids_bufs: [][dynamic]u32,
	col_dicts: []tape.Column_Dict,
	decomp_buf: ^[dynamic]u8,
	def_buf, rep_buf, idx_buf: ^[dynamic]u32,
	zdec: ^zstd.Decoder,
	tolerated, saw_date: ^bool,
	allocator: runtime.Allocator,
) -> tape.Error {
	lf := &r.tree.leaves[ci]
	cnodes: []tape.Node
	out_ids: []u32
	out_dnodes: ^[]tape.Node
	out_has_d: ^bool
	has_d := false
	if projected {
		non_zero_resize(&col_nodes_bufs[ci], rg_rows) or_return
		non_zero_resize(&col_ids_bufs[ci], rg_rows) or_return
		cnodes = col_nodes_bufs[ci][:rg_rows]
		out_ids = col_ids_bufs[ci][:rg_rows]
		out_dnodes = &col_dicts[ci].nodes
		out_has_d = &has_d
	}
	if derr := decode_chunk_pages(
		r.src,
		lf.elem,
		&rg.columns[ci],
		lf.max_def,
		lf.max_rep,
		rg_rows,
		slab,
		cnodes,
		nil,
		nil,
		lax_utf8,
		tolerated,
		r.opts.budget,
		&r.steps,
		decomp_buf,
		def_buf,
		rep_buf,
		idx_buf,
		nil,
		allocator,
		zdec,
		saw_date,
		col_preds,
		row_mask,
		rmask_active,
		skip_masked_nodes,
		out_dnodes,
		out_ids,
		out_has_d,
	); derr != nil {
		return agg_error_detached(derr)
	}
	if projected {
		if has_d {
			col_dicts[ci].ids = out_ids
		} else {
			delete(col_dicts[ci].nodes, allocator)
			col_dicts[ci] = {}
		}
	}
	return nil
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
	proj_cols, perr := make([]bool, ncols_total, allocator)
	if perr != nil {
		return true, perr
	}
	defer delete(proj_cols, allocator)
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
		proj_cols[ci] = true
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
	batch_dicts, bderr := make([]tape.Column_Dict, len(cols), allocator)
	if bderr != nil {
		return true, bderr
	}
	defer delete(batch_dicts, allocator)

	if scan_stats != nil {
		for rgi in r.rg_idx ..< r.rg_end {
			scan_stats.total_rows += u64(max(r.meta.row_groups[rgi].num_rows, 0))
		}
	}

	col_nodes_bufs, cnberr := make([][dynamic]tape.Node, ncols_total, allocator)
	if cnberr != nil { return true, cnberr }
	defer {
		for &b in col_nodes_bufs { delete(b) }
		delete(col_nodes_bufs, allocator)
	}
	col_ids_bufs, ciberr := make([][dynamic]u32, ncols_total, allocator)
	if ciberr != nil { return true, ciberr }
	defer {
		for &b in col_ids_bufs { delete(b) }
		delete(col_ids_bufs, allocator)
	}
	for &b in col_nodes_bufs { b.allocator = allocator }
	for &b in col_ids_bufs { b.allocator = allocator }
	col_dicts, cderr := make([]tape.Column_Dict, ncols_total, allocator)
	if cderr != nil { return true, cderr }
	defer {
		for &d in col_dicts { delete(d.nodes, allocator) }
		delete(col_dicts, allocator)
	}
	eval_done, ederr := make([]bool, ncols_total, allocator)
	if ederr != nil { return true, ederr }
	defer delete(eval_done, allocator)

	slab := make([dynamic]u8, allocator)
	defer delete(slab)
	decomp_buf := make([dynamic]u8, allocator)
	defer delete(decomp_buf)
	def_buf := make([dynamic]u32, allocator)
	defer delete(def_buf)
	rep_buf := make([dynamic]u32, allocator)
	defer delete(rep_buf)
	idx_buf := make([dynamic]u32, allocator)
	defer delete(idx_buf)
	col_preds := make([dynamic]tape.Col_Pred, allocator)
	defer delete(col_preds)
	zdec: zstd.Decoder
	defer zstd.decoder_destroy(&zdec)

	row_mask_buf: []bool
	defer delete(row_mask_buf, allocator)
	lax_utf8 := .Invalid_Utf8 in r.opts.tolerate
	mem_cap := effective_decomp_limit(r.opts.budget)
	proj_count := 0
	for p in proj_cols {
		if p { proj_count += 1 }
	}

	for r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		if rg.num_rows < 0 || rg.num_rows > i64(max(int)) {
			return true, tape.Exceeded{at = 0, kind = .Memory}
		}
		rg_rows := int(rg.num_rows)
		if n_preds > 0 && filter_rows && !resolved_rg_may_match(rg, &r.tree, active_preds, lax_utf8) {
			if scan_stats != nil {
				scan_stats.bytes_pruned += u64(max(rg.total_compressed_size, 0))
			}
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		if (proj_count > 0 || filter_rows) && u64(rg_rows) > mem_cap {
			return true, tape.Exceeded{at = 0, kind = .Memory}
		}
		if proj_count > 0 && (u64(rg_rows) > mem_cap / size_of(tape.Node) || u64(rg_rows) * size_of(tape.Node) > mem_cap / u64(proj_count)) {
			return true, tape.Exceeded{at = 0, kind = .Memory}
		}

		clear(&slab)
		for &d in col_dicts {
			delete(d.nodes, allocator)
			d = {}
		}
		for ci in 0 ..< ncols_total {
			eval_done[ci] = false
		}
		tolerated := false
		saw_date := false

		row_mask: []bool
		rg_dead := false
		if filter_rows && rg_rows > 0 {
			if len(row_mask_buf) < rg_rows {
				new_mask, merr := make([]bool, rg_rows, allocator)
				if merr != nil {
					return true, merr
				}
				delete(row_mask_buf, allocator)
				row_mask_buf = new_mask
			}
			row_mask = row_mask_buf[:rg_rows]
			rmask_active := false

			for pi in 0 ..< n_preds {
				ci := active_preds[pi].col_idx
				if eval_done[ci] { continue }
				eval_done[ci] = true
				clear(&col_preds)
				for pj in pi ..< n_preds {
					if active_preds[pj].col_idx == ci {
						if _, aerr := append(&col_preds, active_preds[pj].pred); aerr != nil {
							return true, aerr
						}
					}
				}
				if derr := agg_decode_rg_col(
					&r, rg, ci, rg_rows, proj_cols[ci], col_preds[:], row_mask,
					rmask_active, true, lax_utf8, &slab, col_nodes_bufs, col_ids_bufs,
					col_dicts, &decomp_buf, &def_buf, &rep_buf, &idx_buf, &zdec,
					&tolerated, &saw_date, allocator,
				); derr != nil {
					return true, derr
				}
				rmask_active = true
				any_row := false
				#no_bounds_check for m in row_mask {
					if m { any_row = true; break }
				}
				if !any_row {
					rg_dead = true
					break
				}
			}
		}

		if rg_dead {
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}

		for ci in 0 ..< ncols_total {
			if !proj_cols[ci] || eval_done[ci] { continue }
			if derr := agg_decode_rg_col(
				&r, rg, ci, rg_rows, true, nil, nil,
				false, false, lax_utf8, &slab, col_nodes_bufs, col_ids_bufs,
				col_dicts, &decomp_buf, &def_buf, &rep_buf, &idx_buf, &zdec,
				&tolerated, &saw_date, allocator,
			); derr != nil {
				return true, derr
			}
		}

		for ci, i in resolved {
			batch_cols[i] = col_nodes_bufs[ci][:rg_rows]
			batch_dicts[i] = col_dicts[ci]
		}
		batch := tape.Column_Batch{
			format   = f,
			src      = slab[:],
			names    = names,
			cols     = batch_cols,
			dicts    = batch_dicts,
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
