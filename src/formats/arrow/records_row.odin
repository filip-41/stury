package arrow

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Row-level column pruning and per-row `tape.Document` construction for `Records`.

@(private, require_results)
analyze_row_demand :: proc(demand: ^tape.Demand, schema: ^Schema, keep_cols: []bool, missing_names: ^[dynamic]string) -> (all_cols: bool, err: tape.Error) {
	col_bad :: #force_inline proc "contextless" (s: ^Schema, ci: int) -> bool {
		return s.fields[ci].name_invalid_utf8
	}
	col_eq :: #force_inline proc "contextless" (s: ^Schema, ci: int, name: string) -> bool {
		return field_name_equals(&s.fields[ci], name)
	}
	return build.analyze_row_demand(demand, schema, keep_cols, missing_names, col_bad, col_eq)
}

@(private, require_results)
build_row_doc :: proc(
	r: ^Records,
	f: ^tape.Format,
	row: int,
	lax_utf8: bool,
	max_nodes: u64,
	max_depth: u64,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	bd := &r.cur_bdata[0]
	backing := r.cur_backing
	tolerated := r.schema_tolerated
	steps := u64(0)
	pruned := r.cur_keep_cols != nil
	kept := r.cur_kept_count

	if !r.info.schema.has_nested {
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
			if cerr != nil {
				free(raw_data(nodes), balloc)
				return {}, cerr
			}
			counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
			counts[0] = {node = tape.ROOT, count = u32(kept)}
		}
		w := 1
		#no_bounds_check for i in 0 ..< kept {
			ci := r.cur_kept_indices[i] if pruned else i
			fld := &r.info.schema.fields[ci]
			if r.opts.budget.steps > 0 {
				steps += 1
				if steps > r.opts.budget.steps {
					free(raw_data(nodes), balloc)
					if raw_data(counts) != nil { free(raw_data(counts), balloc) }
					return {}, tape.Exceeded{at = 0, kind = .Steps}
				}
			}
			klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
			nodes[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
			n, tol, serr := scalar_node_for_cell(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8)
			if serr != nil {
				free(raw_data(nodes), balloc)
				if raw_data(counts) != nil { free(raw_data(counts), balloc) }
				return {}, serr
			}
			tolerated ||= tol
			nodes[w + 1] = n
			w += 2
		}
		flags: tape.Doc_Flags
		present: tape.Facts
		if tolerated { flags += {.Tolerated} }
		set_doc_date_flags(&flags, &present, r.info.schema.has_dates)
		doc = {
			src        = backing,
			nodes      = nodes,
			format     = f,
			flags      = flags,
			present    = present,
			counts     = counts,
			root_close = u64(len(backing)),
			allocator  = balloc,
		}
		if derr := build.builder_dups(&doc, r.opts.dups, nil, r.opts.seed); derr != nil {
			return {}, derr
		}
		return doc, nil
	}

	nodes_dyn, nderr := make([dynamic]tape.Node, 0, 1 + 2 * kept, r.alloc)
	if nderr != nil { return {}, nderr }
	defer delete(nodes_dyn)
	counts_dyn := make([dynamic]tape.Child_Count, r.alloc)
	defer delete(counts_dyn)
	row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
	push_node(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = row_sp}) or_return
	if kept >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(kept)}); aerr != nil { return {}, aerr }
	}
	for i in 0 ..< kept {
		if u64(len(nodes_dyn)) >= max_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		ci := r.cur_kept_indices[i] if pruned else i
		fld := &r.info.schema.fields[ci]
		klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
		push_node(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}) or_return
		emit_value_nodes(&nodes_dyn, &counts_dyn, backing, r.cur_names, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, r.opts.budget.steps) or_return
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	return finish_dyn_doc(backing, nil, u64(len(backing)), tolerated, r.info.schema.has_dates, f, nodes_dyn[:], counts_dyn[:], r.opts.dups, r.opts.seed, balloc)
}

@(private = "file", require_results)
fill_projected_row :: #force_inline proc(
	r: ^Records,
	backing: []u8,
	bd: ^Batch_Data,
	picks: []Flat_Pick,
	hdr_node: tape.Node,
	rn: []tape.Node,
	row: int,
	lax_utf8: bool,
) -> (row_tol: bool, err: tape.Error) {
	rn[0] = hdr_node
	row_tol = r.schema_tolerated
	w := 1
	#no_bounds_check for pk in picks {
		if pk.col_idx < 0 { continue }
		ci := pk.col_idx
		fld := &r.info.schema.fields[ci]
		klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
		rn[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
		n, tol := scalar_node_for_cell(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8) or_return
		row_tol ||= tol
		rn[w + 1] = n
		w += 2
	}
	return row_tol, nil
}

// Direct column-major flat-row projection for `records_scan`, bypassing per-row `build_row_doc` + `build.query` + `builder_dups`.
@(private, require_results)
records_scan_fast_flat :: proc(
	r: ^Records,
	f: ^tape.Format,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	keep_cols: []bool,
	all_cols: bool,
	dups: tape.Duplicates,
	lax_utf8: bool,
	max_nodes: u64,
	balloc: runtime.Allocator,
	active_preds: []Resolved_Col_Pred = nil,
	filter_rows := false,
) -> int {
	limit := len(out)
	if r.batch_idx >= r.batch_end {
		r.at = .Done
		return 0
	}

	root := &demand.nodes[0]
	n_edges := int(root.n_edges)
	picks_stack: [16]Flat_Pick = ---
	picks: []Flat_Pick
	if n_edges <= len(picks_stack) {
		picks = picks_stack[:n_edges]
	} else {
		p, perr := alloc_slice(Flat_Pick, n_edges, balloc)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0
		}
		picks = p
	}

	ncols := len(r.info.schema.fields)
	ps := resolve_flat_picks(demand, 0, r.info.schema.fields, dups, picks)
	row_stride := 1 + 2 * ps.kept_cols
	if u64(row_stride) > max_nodes {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
		return 0
	}

	// Build a single read-only `Partial` template and optional `counts` slice in `balloc` shared by all rows in this call.
	n_paths := len(demand.paths)
	partial, part_err := tape.partial_block(n_paths, ps.ans_per_row, 0, ps.missing_cols, ps.missing_name_bytes, dups, balloc)
	if part_err != nil {
		r.err, r.at = part_err, .Done
		return 0
	}
	path_counts_stack: [16]u32
	path_counts: []u32
	if n_paths <= len(path_counts_stack) {
		path_counts = path_counts_stack[:n_paths]
	} else {
		pc, pcerr := alloc_slice(u32, n_paths, balloc)
		if pcerr != nil {
			r.err, r.at = pcerr, .Done
			return 0
		}
		path_counts = pc
	}
	init_partial_starts(demand, picks, 1, partial, path_counts)

	ki := 0
	miss_w := 0
	mname_w := 0
	for pk in picks {
		if pk.col_idx < 0 {
			copy(partial.names[mname_w:], pk.name)
			partial.missing[miss_w] = {node = tape.ROOT, lo = u32(mname_w), n = u32(len(pk.name))}
			mname_w += len(pk.name)
			miss_w += 1
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
			continue
		}
		val_node := tape.Node_Index(2 + 2 * ki)
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			p := demand.ends[pi]
			partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
			path_counts[p] += 1
		}
		ki += 1
	}

	shared_counts: []tape.Child_Count
	if ncols >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), balloc)
		if cerr != nil {
			r.err, r.at = cerr, .Done
			return 0
		}
		shared_counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
		shared_counts[0] = {node = tape.ROOT, count = u32(ncols)}
	}

	base_flags: tape.Doc_Flags
	base_present: tape.Facts
	if r.schema_tolerated { base_flags += {.Tolerated} }
	set_doc_date_flags(&base_flags, &base_present, ps.has_dates)
	hdr_node := tape.Node{n = u32(row_stride), kind = .Object, role = .Value, spelling = ps.row_sp}

	filled := 0
	#no_bounds_check for filled < limit && records_advance_batch(r) {
		rb := &r.info.batches[r.batch_idx]
		if r.loaded_batch != r.batch_idx {
			if !records_load_batch(r, r.batch_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}

		backing := r.cur_backing
		bd := &r.cur_bdata[0]
		root_close := u64(len(backing))
		rec_span := tape.Record{lo = rb.body_offset, hi = rb.body_offset + rb.body_length}

		if filter_rows {
			want := min(limit - filled, 256)
			match_rows: [256]int = ---
			pred_nodes: [256]tape.Node = ---
			m_cnt := 0
			r_cur := r.row_in_batch
			rb_len := int(rb.length)
			p0 := active_preds[0]
			f0 := &r.info.schema.fields[p0.col_idx]
			c0 := r.col_offs[p0.col_idx]
			for r_cur < rb_len && m_cnt < want {
				scan_n := min(256, rb_len - r_cur)
				if _, serr := fill_flat_column(backing, f0, bd, c0.node_lo, c0.buf_lo, r_cur, r_cur + scan_n, &pred_nodes[0], 1, lax_utf8); serr != nil {
					r.err, r.at = serr, .Done
					return filled
				}
				k := 0
				for k < scan_n && m_cnt < want {
					if tape.col_cell_matches_pred(backing, pred_nodes[k], p0.pred, number_value) {
						ok_rest := true
						for rp in active_preds[1:] {
							fld := &r.info.schema.fields[rp.col_idx]
							co := r.col_offs[rp.col_idx]
							cell, _, cerr := scalar_node_for_cell(backing, fld, bd, co.node_lo, co.buf_lo, r_cur + k, lax_utf8)
							if cerr != nil {
								r.err, r.at = cerr, .Done
								return filled
							}
							if !tape.col_cell_matches_pred(backing, cell, rp.pred, number_value) {
								ok_rest = false
								break
							}
						}
						if ok_rest {
							match_rows[m_cnt] = r_cur + k
							m_cnt += 1
						}
					}
					k += 1
				}
				r_cur += k
			}
			scanned := r_cur - r.row_in_batch
			r.row_in_batch = r_cur
			r.index += u64(scanned)
			if m_cnt == 0 {
				continue
			}
			nodes_raw, nerr := tape.alloc_exact(m_cnt * row_stride * size_of(tape.Node), align_of(tape.Node), balloc)
			if nerr != nil {
				r.err, r.at = nerr, .Done
				return filled
			}
			chunk_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:m_cnt * row_stride]
			for k in 0 ..< m_cnt {
				off := k * row_stride
				rn := chunk_nodes[off : off + row_stride]
				row_tol, ferr := fill_projected_row(r, backing, bd, picks, hdr_node, rn, match_rows[k], lax_utf8)
				if ferr != nil {
					r.err, r.at = ferr, .Done
					return filled
				}
				docs[filled + k] = {
					src        = backing,
					nodes      = rn,
					format     = f,
					partial    = partial,
					flags      = base_flags | ({.Tolerated} if row_tol else {}),
					present    = base_present,
					counts     = shared_counts,
					root_close = root_close,
					allocator  = balloc,
				}
				out[filled + k] = rec_span
			}
			filled += m_cnt
			continue
		}

		r_lo := r.row_in_batch
		chunk_n := min(limit - filled, int(rb.length) - r_lo)
		r_hi := r_lo + chunk_n

		nodes_raw, nerr := tape.alloc_exact(chunk_n * row_stride * size_of(tape.Node), align_of(tape.Node), balloc)
		if nerr != nil {
			r.err, r.at = nerr, .Done
			return filled
		}
		chunk_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:chunk_n * row_stride]

		if !lax_utf8 {
			p_hdr := raw_data(chunk_nodes)
			for _ in 0 ..< chunk_n {
				p_hdr[0] = hdr_node
				p_hdr = p_hdr[row_stride:]
			}
			ki = 0
			for pk in picks {
				if pk.col_idx < 0 { continue }
				ci := pk.col_idx
				fld := &r.info.schema.fields[ci]
				klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
				knode := tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
				p_key := raw_data(chunk_nodes)[1 + 2 * ki:]
				for _ in 0 ..< chunk_n {
					p_key[0] = knode
					p_key = p_key[row_stride:]
				}
				_, serr := fill_flat_column(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, r_lo, r_hi, raw_data(chunk_nodes)[2 + 2 * ki:], row_stride, false)
				if serr != nil {
					r.err, r.at = serr, .Done
					return filled
				}
				ki += 1
			}
			for k in 0 ..< chunk_n {
				off := k * row_stride
				docs[filled + k] = {
					src        = backing,
					nodes      = chunk_nodes[off : off + row_stride],
					format     = f,
					partial    = partial,
					flags      = base_flags,
					present    = base_present,
					counts     = shared_counts,
					root_close = root_close,
					allocator  = balloc,
				}
				out[filled + k] = rec_span
			}
			filled += chunk_n
			r.row_in_batch = r_hi
			r.index += u64(chunk_n)
		} else {
			for k in 0 ..< chunk_n {
				off := k * row_stride
				rn := chunk_nodes[off : off + row_stride]
				row_tol, ferr := fill_projected_row(r, backing, bd, picks, hdr_node, rn, r_lo + k, true)
				if ferr != nil {
					r.err, r.at = ferr, .Done
					return filled
				}
				docs[filled] = {
					src        = backing,
					nodes      = rn,
					format     = f,
					partial    = partial,
					flags      = base_flags | ({.Tolerated} if row_tol else {}),
					present    = base_present,
					counts     = shared_counts,
					root_close = root_close,
					allocator  = balloc,
				}
				out[filled] = rec_span
				filled += 1
				r.row_in_batch += 1
				r.index += 1
			}
		}
	}

	if r.batch_idx >= r.batch_end {
		r.at = .Done
	}
	return filled
}

@(private)
Resolved_Col_Pred :: struct {
	col_idx: int,
	pred:    tape.Col_Pred,
}

@(private = "file", require_results)
pred_matches_field :: proc "contextless" (fld: ^Field, pred: tape.Col_Pred) -> bool {
	if pred.op == .Is_Null || pred.op == .Is_Not_Null {
		return true
	}
	kind: tape.Col_Scalar_Kind
	#partial switch fld.kind {
	case .Int:               kind = .Int64 if fld.bit_width >= 64 else .Int32
	case .Floating_Point:    kind = .Float
	case .Bool:              kind = .Bool
	case .Utf8, .Large_Utf8: kind = .Utf8
	}
	return tape.col_pred_matches_kind(kind, pred)
}

@(private, require_results)
resolve_col_preds :: proc "contextless" (
	schema: ^Schema,
	filter: ^tape.Col_Filter,
	has_dup_cols: bool,
	out: []Resolved_Col_Pred,
) -> (n: int, always_false: bool) {
	if filter == nil || len(filter.preds) == 0 || has_dup_cols {
		return 0, false
	}
	for pred in filter.preds {
		found_ci := find_field_index(schema.fields, pred.column, .First)
		if found_ci < 0 {
			if pred.op != .Is_Null {
				return 0, true
			}
			continue
		}
		if !pred_matches_field(&schema.fields[found_ci], pred) {
			continue
		}
		if n < len(out) {
			out[n] = {col_idx = found_ci, pred = pred}
			n += 1
		}
	}
	return n, false
}

// Column-major flat batch chunk view borrowed from `Records` until the next call or `tape.destroy_records`.
Flat_Batch_Chunk :: struct {
	backing:  []u8,
	cols:     [][]tape.Node, // one slice per requested `col_names` entry (`nil` when absent)
	num_rows: int,
	format:   ^tape.Format,
}

// Advances `r` by up to `max_rows` rows in flat column-major form, decoding only `col_names` into caller-owned `col_bufs`.
// Returns `supported = false` when the schema is nested, has duplicate columns, uses a step budget, or tolerates invalid UTF-8.
@(require_results)
records_next_flat_chunk :: proc(
	r: ^Records,
	col_names: []string,
	col_bufs: [][]tape.Node,
	out_cols: [][]tape.Node,
	max_rows: int,
	allocator := context.allocator,
) -> (chunk: Flat_Batch_Chunk, has_chunk: bool, supported: bool) {
	if !records_ensure_init(r, allocator) {
		return {}, false, true
	}
	if r.info.schema.has_nested || r.has_dup_cols || r.opts.budget.steps != 0 || .Invalid_Utf8 in r.opts.tolerate {
		return {}, false, false
	}
	if len(col_bufs) < len(col_names) || len(out_cols) < len(col_names) || max_rows <= 0 {
		return {}, false, false
	}
	ncols := len(r.info.schema.fields)
	if ncols > 0 && len(r.demand_keep_buf) < ncols {
		if rerr := resize(&r.demand_keep_buf, ncols); rerr != nil {
			r.err, r.at = rerr, .Done
			return {}, false, true
		}
	}
	keep_cols := r.demand_keep_buf[:ncols]
	if ncols > 0 {
		runtime.mem_zero(raw_data(keep_cols), ncols * size_of(bool))
	}
	ci_stack: [32]int = ---
	col_indices: []int
	heap_ci: []int
	if len(col_names) <= len(ci_stack) {
		col_indices = ci_stack[:len(col_names)]
	} else {
		hi, herr := alloc_slice(int, len(col_names), r.alloc)
		if herr != nil {
			r.err, r.at = herr, .Done
			return {}, false, true
		}
		heap_ci = hi
		col_indices = hi
	}
	defer delete(heap_ci, r.alloc)
	for name, i in col_names {
		ci := find_field_index(r.info.schema.fields, name, .First)
		col_indices[i] = ci
		if ci >= 0 {
			keep_cols[ci] = true
		}
	}
	all_cols := all_bools_true(keep_cols)

	if records_advance_batch(r) {
		rb := &r.info.batches[r.batch_idx]
		if !records_load_batch(r, r.batch_idx, false, keep_cols, all_cols) {
			return {}, false, true
		}
		r_lo := r.row_in_batch
		take := min(max_rows, int(rb.length) - r_lo)
		r_hi := r_lo + take
		backing := r.cur_backing
		bd := &r.cur_bdata[0]
		for ci, i in col_indices {
			out_cols[i] = nil
			if ci >= 0 {
				if len(col_bufs[i]) < take {
					return {}, false, false
				}
				if _, serr := fill_flat_column(backing, &r.info.schema.fields[ci], bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, r_lo, r_hi, raw_data(col_bufs[i]), 1, false); serr != nil {
					r.err, r.at = serr, .Done
					return {}, false, true
				}
				out_cols[i] = col_bufs[i][:take]
			}
		}
		r.row_in_batch = r_hi
		r.index += u64(take)
		if r.row_in_batch >= int(rb.length) {
			r.batch_idx += 1
			r.row_in_batch = 0
			if r.batch_idx >= r.batch_end {
				r.at = .Done
			}
		}
		return {
			backing  = backing,
			cols     = out_cols[:len(col_names)],
			num_rows = take,
			format   = &FORMATS[r.spec],
		}, true, true
	}
	r.at = .Done
	return {}, false, true
}
