package arrow

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Row-level column pruning and per-row `tape.Document` construction for `Records`.

@(private, require_results)
build_row_doc :: proc(
	r: ^Records,
	f: ^tape.Format,
	row: int,
	lax_utf8: bool,
	max_nodes: u64,
	max_depth: u64,
	batch_mem: ^u64,
	balloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	bd := &r.cur_bdata[0]
	backing := r.cur_backing
	tolerated := r.schema_tolerated
	pruned := r.cur_keep_cols != nil
	kept := r.cur_kept_count

	if !r.info.schema.has_nested {
		total := 1 + 2 * kept
		if u64(total) > max_nodes {
			return {}, tape.Exceeded{at = 0, kind = .Nodes}
		}
		if r.opts.budget.memory > 0 {
			tape.charge_meta_mem(batch_mem, u64(total) * size_of(tape.Node), r.opts.budget, 0) or_return
		}
		nodes_raw, nerr := tape.alloc_exact(total * size_of(tape.Node), align_of(tape.Node), balloc)
		if nerr != nil { return {}, nerr }
		nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total]
		row_sp := u16(min(kept, int(tape.MAX_CHILDREN)))
		nodes[0] = {n = u32(total), kind = .Object, role = .Value, spelling = row_sp}
		counts: []tape.Child_Count
		if kept >= int(tape.MAX_CHILDREN) {
			if r.opts.budget.memory > 0 {
				if cerr := tape.charge_meta_mem(batch_mem, size_of(tape.Child_Count), r.opts.budget, 0); cerr != nil {
					free(raw_data(nodes), balloc)
					return {}, cerr
				}
			}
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
				r.steps += 1
				if r.steps > r.opts.budget.steps {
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

	if max_nodes == 0 {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	init_cap := int(min(u64(1 + 2 * kept), max_nodes))
	if r.opts.budget.memory > 0 {
		tape.charge_meta_mem(batch_mem, u64(init_cap) * size_of(tape.Node), r.opts.budget, 0) or_return
	}
	nodes_dyn, nderr := make([dynamic]tape.Node, 0, init_cap, r.alloc)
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
		mem_lim := tape.effective_decomp_limit(r.opts.budget)
		emit_lim := Emit_Limits{
			max_nodes = max_nodes,
			eff_lim   = min(max_nodes, mem_lim / size_of(tape.Node)),
			mem_limit = mem_lim,
			max_depth = max_depth,
			max_steps = r.opts.budget.steps,
		}
		emit_value_nodes(&nodes_dyn, &counts_dyn, backing, r.cur_names, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8, &tolerated, 2, &r.steps, &emit_lim) or_return
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))
	flags: tape.Doc_Flags
	present: tape.Facts
	if tolerated { flags += {.Tolerated} }
	set_doc_date_flags(&flags, &present, r.info.schema.has_dates)
	return build.finish_dyn_doc(backing, nil, u64(len(backing)), flags, present, f, nodes_dyn[:], counts_dyn[:], r.opts.dups, r.opts.seed, balloc)
}

@(private = "file", require_results)
fill_projected_row :: #force_inline proc(
	r: ^Records,
	backing: []u8,
	bd: ^Batch_Data,
	picks: []build.Flat_Pick,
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
	batch_mem: ^u64,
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
	picks_stack: [16]build.Flat_Pick = ---
	heap_picks: []build.Flat_Pick
	picks: []build.Flat_Pick
	if n_edges <= len(picks_stack) {
		picks = picks_stack[:n_edges]
	} else {
		p, perr := tape.alloc_slice(build.Flat_Pick, n_edges, r.alloc)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0
		}
		heap_picks = p
		picks = p
	}
	defer delete(heap_picks, r.alloc)

	ncols := len(r.info.schema.fields)
	ps, pserr := resolve_flat_picks(demand, 0, r.info.schema.fields, dups, picks)
	if pserr != nil {
		r.err, r.at = pserr, .Done
		return 0
	}
	row_stride := 1 + 2 * ps.kept_cols
	if u64(row_stride) > max_nodes || row_stride > max(int) / size_of(tape.Node) {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
		return 0
	}
	max_chunk_rows := max(int) / (row_stride * size_of(tape.Node))

	// Build a single read-only `Partial` template and optional `counts` slice in `balloc` shared by all rows in this call.
	n_paths := len(demand.paths)
	if r.opts.budget.memory > 0 {
		p_dummy: tape.Partial
		part_bytes := u64(size_of(tape.Partial)) + u64(n_paths + 1) * size_of(u32) +
			u64(ps.ans_per_row) * size_of(p_dummy.answers[0]) +
			u64(ps.missing_cols) * size_of(p_dummy.missing[0]) +
			u64(ps.missing_name_bytes)
		if cerr := tape.charge_meta_mem(batch_mem, part_bytes, r.opts.budget, 0); cerr != nil {
			r.err, r.at = cerr, .Done
			return 0
		}
	}
	partial, part_err := tape.partial_block(n_paths, ps.ans_per_row, 0, ps.missing_cols, ps.missing_name_bytes, dups, balloc)
	if part_err != nil {
		r.err, r.at = part_err, .Done
		return 0
	}
	path_counts_stack: [16]u32
	heap_pc: []u32
	path_counts: []u32
	if n_paths <= len(path_counts_stack) {
		path_counts = path_counts_stack[:n_paths]
	} else {
		pc, pcerr := tape.alloc_slice(u32, n_paths, r.alloc)
		if pcerr != nil {
			r.err, r.at = pcerr, .Done
			return 0
		}
		heap_pc = pc
		path_counts = pc
	}
	defer delete(heap_pc, r.alloc)
	build.init_partial_starts(demand, picks, 1, partial, path_counts)
	build.fill_flat_row_partial(demand, picks, nil, partial, path_counts)

	shared_counts: []tape.Child_Count
	if ncols >= int(tape.MAX_CHILDREN) {
		if r.opts.budget.memory > 0 {
			if cerr := tape.charge_meta_mem(batch_mem, size_of(tape.Child_Count), r.opts.budget, 0); cerr != nil {
				r.err, r.at = cerr, .Done
				return 0
			}
		}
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
		base_doc := tape.Document{
			src        = backing,
			format     = f,
			partial    = partial,
			flags      = base_flags,
			present    = base_present,
			counts     = shared_counts,
			root_close = root_close,
			allocator  = balloc,
		}

		if filter_rows {
			want := min(limit - filled, 256, max_chunk_rows)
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
					if tape.col_cell_matches_pred(backing, pred_nodes[k], p0.pred, tape.binary_number_value) {
						ok_rest := true
						for rp in active_preds[1:] {
							fld := &r.info.schema.fields[rp.col_idx]
							co := r.col_offs[rp.col_idx]
							cell, _, cerr := scalar_node_for_cell(backing, fld, bd, co.node_lo, co.buf_lo, r_cur + k, lax_utf8)
							if cerr != nil {
								r.err, r.at = cerr, .Done
								return filled
							}
							if !tape.col_cell_matches_pred(backing, cell, rp.pred, tape.binary_number_value) {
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
			chunk_bytes := u64(m_cnt) * u64(row_stride) * size_of(tape.Node)
			if r.opts.budget.memory > 0 {
				if cerr := tape.charge_meta_mem(batch_mem, chunk_bytes, r.opts.budget, 0); cerr != nil {
					r.err, r.at = cerr, .Done
					return filled
				}
			}
			nodes_raw, nerr := tape.alloc_exact(int(chunk_bytes), align_of(tape.Node), balloc)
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
				d := base_doc
				d.nodes = rn
				if row_tol { d.flags += {.Tolerated} }
				docs[filled + k] = d
				out[filled + k] = rec_span
			}
			filled += m_cnt
			continue
		}

		r_lo := r.row_in_batch
		chunk_n := min(limit - filled, int(rb.length) - r_lo, max_chunk_rows)
		r_hi := r_lo + chunk_n

		chunk_bytes := u64(chunk_n) * u64(row_stride) * size_of(tape.Node)
		if r.opts.budget.memory > 0 {
			if cerr := tape.charge_meta_mem(batch_mem, chunk_bytes, r.opts.budget, 0); cerr != nil {
				r.err, r.at = cerr, .Done
				return filled
			}
		}
		nodes_raw, nerr := tape.alloc_exact(int(chunk_bytes), align_of(tape.Node), balloc)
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
			ki := 0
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
				d := base_doc
				d.nodes = chunk_nodes[off : off + row_stride]
				docs[filled + k] = d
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
				d := base_doc
				d.nodes = rn
				if row_tol { d.flags += {.Tolerated} }
				docs[filled] = d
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
