package arrow

import "base:runtime"
import "core:math"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Row-level column pruning and per-row `tape.Document` construction for `Records`.

@(private, require_results)
analyze_row_demand :: proc(demand: ^tape.Demand, schema: ^Schema, keep_cols: []bool, missing_names: ^[dynamic]string) -> (all_cols: bool, err: tape.Error) {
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
	for &fld, ci in schema.fields {
		if fld.name_invalid_utf8 {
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
			for &fld, ci in schema.fields {
				if field_name_equals(&fld, sname) {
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

@(private, require_results)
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

@(private)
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
			if cerr != nil { return {}, cerr }
			counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
			counts[0] = {node = tape.ROOT, count = u32(kept)}
		}
		w := 1
		if pruned {
			#no_bounds_check for ci in r.cur_kept_indices {
				fld := &r.info.schema.fields[ci]
				if r.opts.budget.steps > 0 {
					steps += 1
					if steps > r.opts.budget.steps {
						return {}, tape.Exceeded{at = 0, kind = .Steps}
					}
				}
				klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
				nodes[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
				w += 1
				n, tol, serr := scalar_node_for_cell(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8)
				if serr != nil { return {}, serr }
				tolerated ||= tol
				nodes[w] = n
				w += 1
			}
		} else {
			#no_bounds_check for &fld, ci in r.info.schema.fields {
				if r.opts.budget.steps > 0 {
					steps += 1
					if steps > r.opts.budget.steps {
						return {}, tape.Exceeded{at = 0, kind = .Steps}
					}
				}
				klo, kn := field_name_span(&fld, r.cur_names, r.col_offs[ci].node_lo)
				nodes[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}
				w += 1
				n, tol, serr := scalar_node_for_cell(backing, &fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8)
				if serr != nil { return {}, serr }
				tolerated ||= tol
				nodes[w] = n
				w += 1
			}
		}
		flags: tape.Doc_Flags
		if tolerated { flags += {.Tolerated} }
		doc = {
			src        = backing,
			nodes      = nodes,
			format     = f,
			flags      = flags,
			counts     = counts,
			root_close = u64(len(backing)),
			allocator  = balloc,
		}
		if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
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
	if _, aerr := append(&nodes_dyn, tape.Node{kind = .Object, role = .Value, spelling = row_sp}); aerr != nil { return {}, aerr }
	if kept >= int(tape.MAX_CHILDREN) {
		if _, aerr := append(&counts_dyn, tape.Child_Count{node = tape.ROOT, count = u32(kept)}); aerr != nil { return {}, aerr }
	}
	if pruned {
		for ci in r.cur_kept_indices {
			if u64(len(nodes_dyn)) >= max_nodes {
				return {}, tape.Exceeded{at = 0, kind = .Nodes}
			}
			fld := &r.info.schema.fields[ci]
			klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
			if _, aerr := append(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}); aerr != nil { return {}, aerr }
			emit_value_nodes(&nodes_dyn, &counts_dyn, backing, r.cur_names, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, r.opts.budget.steps) or_return
		}
	} else {
		for &fld, ci in r.info.schema.fields {
			if u64(len(nodes_dyn)) >= max_nodes {
				return {}, tape.Exceeded{at = 0, kind = .Nodes}
			}
			klo, kn := field_name_span(&fld, r.cur_names, r.col_offs[ci].node_lo)
			if _, aerr := append(&nodes_dyn, tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}); aerr != nil { return {}, aerr }
			emit_value_nodes(&nodes_dyn, &counts_dyn, backing, r.cur_names, &fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, row, lax_utf8, &tolerated, max_nodes, 2, max_depth, &steps, r.opts.budget.steps) or_return
		}
	}
	nodes_dyn[0].n = u32(len(nodes_dyn))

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
	flags: tape.Doc_Flags
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = backing,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		counts     = out_counts,
		root_close = u64(len(backing)),
		allocator  = balloc,
	}
	if derr := build.builder_dups(&doc, r.opts.dups, nil); derr != nil {
		return {}, derr
	}
	return doc, nil
}

@(private, require_results)
is_fast_row_demand :: proc "contextless" (demand: ^tape.Demand) -> bool {
	if demand == nil || len(demand.nodes) == 0 {
		return false
	}
	root := &demand.nodes[0]
	if root.n_ends != 0 || root.descend != 0 || root.n_edges == 0 || root.n_edges != root.names {
		return false
	}
	for cei in root.edges ..< root.edges + root.n_edges {
		if _, is_name := demand.edges[cei].step.(tape.Name); !is_name {
			return false
		}
		to := &demand.nodes[demand.edges[cei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return false
		}
		if .Keys in to.flags || .Whole not_in to.flags {
			return false
		}
	}
	return true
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

	Row_Pick :: struct {
		name:    string,
		col_idx: int,
		path_lo: u32,
		path_n:  u32,
	}

	root := &demand.nodes[0]
	n_edges := int(root.n_edges)
	picks_stack: [16]Row_Pick = ---
	picks: []Row_Pick
	if n_edges <= len(picks_stack) {
		picks = picks_stack[:n_edges]
	} else {
		p, perr := alloc_slice(Row_Pick, n_edges, balloc)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0
		}
		picks = p
	}

	ncols := len(r.info.schema.fields)
	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	total_answers := 0
	for i in 0 ..< n_edges {
		ce := demand.edges[root.edges + u32(i)]
		cname := string(ce.step.(tape.Name))
		to := &demand.nodes[ce.to]
		found_ci := -1
		for &fld, ci in r.info.schema.fields {
			if field_name_equals(&fld, cname) {
				found_ci = ci
				if dups == .First { break }
			}
		}
		picks[i] = {name = cname, col_idx = found_ci, path_lo = to.ends, path_n = to.n_ends}
		total_answers += int(to.n_ends)
		if found_ci >= 0 {
			kept_cols += 1
		} else {
			missing_cols += 1
			missing_name_bytes += len(cname)
		}
	}

	row_stride := 1 + 2 * kept_cols
	if u64(row_stride) > max_nodes {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
		return 0
	}

	in_schema_order := kept_cols == ncols && missing_cols == 0
	if in_schema_order {
		seen_idx := 0
		for pk in picks {
			if pk.col_idx != seen_idx {
				in_schema_order = false
				break
			}
			seen_idx += 1
		}
	}
	row_partial_flag := tape.CONTAINER_PARTIAL if !in_schema_order else u16(0)
	row_sp := u16(min(ncols, int(tape.MAX_CHILDREN))) | row_partial_flag

	// Build a single read-only `Partial` template and optional `counts` slice in `balloc` shared by all rows in this call.
	n_paths := len(demand.paths)
	partial, part_err := tape.partial_block(n_paths, total_answers, 0, missing_cols, missing_name_bytes, dups, balloc)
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
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += 1
		}
	}
	acc := u32(0)
	for p in 0 ..< n_paths {
		partial.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial.starts[p]
	}
	partial.starts[n_paths] = acc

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
	if r.schema_tolerated { base_flags += {.Tolerated} }
	hdr_node := tape.Node{n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}

	filled := 0
	#no_bounds_check for filled < limit && r.batch_idx < r.batch_end {
		rb := &r.info.batches[r.batch_idx]
		if r.row_in_batch >= int(rb.length) {
			r.batch_idx += 1
			r.row_in_batch = 0
			continue
		}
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
					if arrow_cell_matches_pred(backing, pred_nodes[k], p0.pred) {
						ok_rest := true
						for rp in active_preds[1:] {
							fld := &r.info.schema.fields[rp.col_idx]
							co := r.col_offs[rp.col_idx]
							cell, _, cerr := scalar_node_for_cell(backing, fld, bd, co.node_lo, co.buf_lo, r_cur + k, lax_utf8)
							if cerr != nil {
								r.err, r.at = cerr, .Done
								return filled
							}
							if !arrow_cell_matches_pred(backing, cell, rp.pred) {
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
				mrow := match_rows[k]
				off := k * row_stride
				rn := chunk_nodes[off : off + row_stride]
				rn[0] = hdr_node
				row_tol := r.schema_tolerated
				w := 1
				for pk in picks {
					if pk.col_idx < 0 { continue }
					ci := pk.col_idx
					fld := &r.info.schema.fields[ci]
					klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
					rn[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
					n, tol, serr := scalar_node_for_cell(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, mrow, lax_utf8)
					if serr != nil {
						r.err, r.at = serr, .Done
						return filled
					}
					row_tol ||= tol
					rn[w + 1] = n
					w += 2
				}
				flags := tape.Doc_Flags{.Tolerated} if row_tol else tape.Doc_Flags{}
				docs[filled + k] = {
					src        = backing,
					nodes      = rn,
					format     = f,
					partial    = partial,
					flags      = flags,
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
				rn[0] = hdr_node
				row_tol := r.schema_tolerated
				w := 1
				for pk in picks {
					if pk.col_idx < 0 { continue }
					ci := pk.col_idx
					fld := &r.info.schema.fields[ci]
					klo, kn := field_name_span(fld, r.cur_names, r.col_offs[ci].node_lo)
					rn[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
					n, tol, serr := scalar_node_for_cell(backing, fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, r_lo + k, true)
					if serr != nil {
						r.err, r.at = serr, .Done
						return filled
					}
					row_tol ||= tol
					rn[w + 1] = n
					w += 2
				}
				flags := tape.Doc_Flags{.Tolerated} if row_tol else tape.Doc_Flags{}
				docs[filled] = {
					src        = backing,
					nodes      = rn,
					format     = f,
					partial    = partial,
					flags      = flags,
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
MAX_PUSHED_PREDS :: 16

@(private)
Resolved_Col_Pred :: struct {
	col_idx: int,
	pred:    Col_Pred,
}

@(private = "file", require_results)
pred_matches_field :: proc "contextless" (fld: ^Field, pred: Col_Pred) -> bool {
	if pred.op == .Is_Null || pred.op == .Is_Not_Null {
		return true
	}
	#partial switch fld.kind {
	case .Int:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:
			if math.is_nan(v) { return false }
			return fld.bit_width < 64 || math.abs(v) < 9_007_199_254_740_992.0
		}
	case .Floating_Point:
		#partial switch v in pred.value {
		case i64, u64: return true
		case f64:      return !math.is_nan(v)
		}
	case .Bool:
		_, ok := pred.value.(bool)
		return ok
	case .Utf8, .Large_Utf8:
		_, ok := pred.value.(string)
		return ok
	}
	return false
}

@(private, require_results)
resolve_col_preds :: proc "contextless" (
	schema: ^Schema,
	filter: ^Col_Filter,
	has_dup_cols: bool,
	out: []Resolved_Col_Pred,
) -> (n: int, always_false: bool) {
	if filter == nil || len(filter.preds) == 0 || has_dup_cols {
		return 0, false
	}
	for pred in filter.preds {
		found_ci := -1
		for &fld, ci in schema.fields {
			if field_name_equals(&fld, pred.column) {
				found_ci = ci
				break
			}
		}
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

@(private = "file", require_results)
arrow_cmp_ord :: #force_inline proc "contextless" (a, b: $T, op: Col_Op) -> bool {
	#partial switch op {
	case .Eq: return a == b
	case .Ne: return a != b
	case .Lt: return a < b
	case .Le: return a <= b
	case .Gt: return a > b
	case .Ge: return a >= b
	}
	return false
}

@(private, require_results)
arrow_cell_matches_pred :: proc "contextless" (backing: []u8, cell: tape.Node, pred: Col_Pred) -> bool #no_bounds_check {
	if pred.op == .Is_Null { return cell.kind == .Null }
	if pred.op == .Is_Not_Null { return cell.kind != .Null }
	if cell.kind == .Null { return false }

	#partial switch cell.kind {
	case .True, .False:
		bv, ok := pred.value.(bool)
		if !ok { return false }
		a := cell.kind == .True
		#partial switch pred.op {
		case .Eq: return a == bv
		case .Ne: return a != bv
		case .Lt: return !a && bv
		case .Le: return !a || bv
		case .Gt: return a && !bv
		case .Ge: return a || !bv
		}
	case .Number:
		num := number_value(backing, cell)
		switch num.kind {
		case .Int:
			ai := i64(num.bits)
			#partial switch pv in pred.value {
			case i64: return arrow_cmp_ord(ai, pv, pred.op)
			case u64:
				if ai < 0 { return pred.op == .Ne || pred.op == .Lt || pred.op == .Le }
				return arrow_cmp_ord(u64(ai), pv, pred.op)
			case f64: return arrow_cmp_ord(f64(ai), pv, pred.op)
			}
		case .Uint:
			au := num.bits
			#partial switch pv in pred.value {
			case u64: return arrow_cmp_ord(au, pv, pred.op)
			case i64:
				if pv < 0 { return pred.op == .Ne || pred.op == .Gt || pred.op == .Ge }
				return arrow_cmp_ord(au, u64(pv), pred.op)
			case f64: return arrow_cmp_ord(f64(au), pv, pred.op)
			}
		case .Float:
			af := transmute(f64)num.bits
			pf: f64
			#partial switch pv in pred.value {
			case f64: pf = pv
			case i64: pf = f64(pv)
			case u64: pf = f64(pv)
			case:     return false
			}
			return arrow_cmp_ord(af, pf, pred.op)
		case .Wide:
			return false
		}
	case .String, .Bytes:
		sv, ok := pred.value.(string)
		if !ok { return false }
		if cell.spelling & tape.SPELLING_LAX != 0 && (pred.op == .Eq || pred.op == .Ne) {
			ptok := tape.Token{lo = 0, n = u32(len(sv)), kind = .String}
			eq := same_text(backing, cell, transmute([]u8)sv, ptok)
			return eq if pred.op == .Eq else !eq
		}
		return arrow_cmp_ord(string(backing[cell.lo:][:cell.n]), sv, pred.op)
	}
	return false
}

// Column-major flat batch chunk view borrowed from `Records` until the next call or `tape.destroy_records`.
Flat_Batch_Chunk :: struct {
	backing:   []u8,
	cols:      [][]tape.Node, // one slice per requested `col_names` entry (`nil` when absent)
	num_rows:  int,
	tolerated: bool,
	format:    ^tape.Format,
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
	if ncols > 0 {
		if len(r.demand_keep_buf) < ncols {
			if rerr := resize(&r.demand_keep_buf, ncols); rerr != nil {
				r.err, r.at = rerr, .Done
				return {}, false, true
			}
		}
	}
	keep_cols := r.demand_keep_buf[:ncols]
	if ncols > 0 {
		runtime.mem_zero(raw_data(keep_cols), ncols * size_of(bool))
	}
	all_cols := ncols == 0
	for name in col_names {
		for &fld, ci in r.info.schema.fields {
			if field_name_equals(&fld, name) {
				keep_cols[ci] = true
				break
			}
		}
	}
	if !all_cols {
		all_kept := true
		for k in keep_cols {
			if !k { all_kept = false; break }
		}
		all_cols = all_kept
	}

	for r.batch_idx < r.batch_end {
		rb := &r.info.batches[r.batch_idx]
		if r.row_in_batch >= int(rb.length) {
			r.batch_idx += 1
			r.row_in_batch = 0
			continue
		}
		if r.loaded_batch != r.batch_idx {
			if !records_load_batch(r, r.batch_idx, false, keep_cols, all_cols) {
				return {}, false, true
			}
		}
		r_lo := r.row_in_batch
		take := min(max_rows, int(rb.length) - r_lo)
		r_hi := r_lo + take
		backing := r.cur_backing
		bd := &r.cur_bdata[0]
		for name, i in col_names {
			out_cols[i] = nil
			for &fld, ci in r.info.schema.fields {
				if field_name_equals(&fld, name) {
					if len(col_bufs[i]) < take {
						return {}, false, false
					}
					if _, serr := fill_flat_column(backing, &fld, bd, r.col_offs[ci].node_lo, r.col_offs[ci].buf_lo, r_lo, r_hi, raw_data(col_bufs[i]), 1, false); serr != nil {
						r.err, r.at = serr, .Done
						return {}, false, true
					}
					out_cols[i] = col_bufs[i][:take]
					break
				}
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
			backing   = backing,
			cols      = out_cols[:len(col_names)],
			num_rows  = take,
			tolerated = r.schema_tolerated,
			format    = &FORMATS[r.spec],
		}, true, true
	}
	r.at = .Done
	return {}, false, true
}
