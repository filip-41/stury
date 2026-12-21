package parquet

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Fast direct partial document builder for depth-2 table projections and shared partial-row attachment
// for pruned flat/nested scans.

@(private, require_results)
attach_pruned_partial :: proc(
	full_doc: ^tape.Document,
	qdoc: ^tape.Document,
	ncols: int,
	missing_names: []string,
	dups: tape.Duplicates,
	allocator: runtime.Allocator,
) -> tape.Error {
	// Mark column-pruned row objects partial with the full schema column count so `tape.length`,
	// `tape.member` (`.Not_Loaded` on pruned columns, `.Missing` on absent demanded names), and writers
	// uphold the partial-document contract. Walk via `tape.node_after` because `builder_dups` may have compacted `nodes`.
	total_rows := 0
	if len(full_doc.nodes) > 0 {
		total_rows = int(full_doc.counts[0].count) if len(full_doc.counts) > 0 && full_doc.counts[0].node == tape.ROOT else int(full_doc.nodes[0].spelling & tape.MAX_CHILDREN)
	}
	pruned_sp := u16(min(ncols, int(tape.MAX_CHILDREN))) | tape.CONTAINER_PARTIAL
	wide_cols := ncols >= int(tape.MAX_CHILDREN)
	new_counts: []tape.Child_Count
	ci := 0
	if wide_cols {
		need_root := total_rows >= int(tape.MAX_CHILDREN)
		need_n := (1 if need_root else 0) + total_rows
		craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return cerr }
		new_counts = ([^]tape.Child_Count)(raw_data(craw))[:need_n]
		if need_root {
			new_counts[0] = {node = tape.ROOT, count = u32(total_rows)}
			ci = 1
		}
	}
	row_count := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		full_doc.nodes[r_off].spelling = pruned_sp
		if wide_cols && ci < len(new_counts) {
			new_counts[ci] = {node = r_off, count = u32(ncols)}
			ci += 1
		}
		row_count += 1
	}
	if wide_cols {
		if raw_data(full_doc.counts) != nil {
			free(raw_data(full_doc.counts), allocator)
		}
		full_doc.counts = new_counts[:ci]
	}

	if len(missing_names) == 0 || row_count == 0 {
		full_doc.partial = qdoc.partial
		qdoc.partial = nil
		return nil
	}

	old := qdoc.partial
	old_missing := old.missing if old != nil else nil
	if u64(row_count) > u64(max(int)) / u64(len(missing_names)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	p, nw, perr := tape.partial_extend(old, missing_names, row_count * len(missing_names), dups, allocator)
	if perr != nil { return perr }
	oi := 0
	mw := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		for oi < len(old_missing) && old_missing[oi].node < r_off {
			om := old_missing[oi]
			p.missing[mw] = {node = om.node, lo = om.lo + nw, n = om.n}
			mw += 1
			oi += 1
		}
		nlo := u32(0)
		for m in missing_names {
			p.missing[mw] = {node = r_off, lo = nlo, n = u32(len(m))}
			nlo += u32(len(m))
			mw += 1
		}
	}
	for oi < len(old_missing) {
		om := old_missing[oi]
		p.missing[mw] = {node = om.node, lo = om.lo + nw, n = om.n}
		mw += 1
		oi += 1
	}
	full_doc.partial = p
	return nil
}

@(private, require_results)
build_partial_fast :: proc(
	owned_src: []u8,
	f: ^tape.Format,
	cols: []Schema_Element,
	key_nodes: []tape.Node,
	meta: ^File_Meta_Data,
	decoded_rgs: []Decoded_RG,
	sel_rows: int,
	demand: ^tape.Demand,
	plan: build.Columnar_Demand_Plan,
	opts: Options,
	tolerated: bool,
	steps_used: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	// Caller verified `ops_build.is_flat_table_demand(demand, dups, len(cols), true)`.
	re := demand.edges[demand.nodes[0].edges]
	row_partial, is_index_step := build.flat_row_partial(re.step, meta.num_rows)
	rn := &demand.nodes[re.to]
	picks, perr := make([]build.Flat_Pick, int(rn.n_edges), allocator)
	if perr != nil { return {}, perr }
	defer delete(picks, allocator)

	dups := tape.read_dups(f, opts.dups)
	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	for i in 0 ..< int(rn.n_edges) {
		ce := demand.edges[rn.edges + u32(i)]
		cname := string(ce.step.(tape.Name))
		to := &demand.nodes[ce.to]
		found_ci := -1
		for &se, ci in cols {
			if name_equals(se.name, schema_elem_invalid_utf8(se.name, tolerated), cname) {
				found_ci = ci
				if dups == .First { break }
			}
		}
		mname_lo := u32(0)
		if found_ci >= 0 {
			kept_cols += 1
		} else {
			if len(cname) > max(int) - missing_name_bytes || u64(missing_name_bytes) + u64(len(cname)) > u64(max(u32)) {
				return {}, tape.Exceeded{at = 0, kind = .Memory}
			}
			mname_lo = u32(missing_name_bytes)
			missing_cols += 1
			missing_name_bytes += len(cname)
		}
		picks[i] = {name = cname, col_idx = found_ci, path_lo = to.ends, path_n = to.n_ends, mname_lo = mname_lo}
	}

	if kept_cols == 0 && opts.budget.steps > 0 {
		steps := steps_used
		tape.step_charge(&steps, opts.budget.steps, u64(sel_rows)) or_return
	}
	_, total_nodes_u64 := build.check_flat_nodes(i64(sel_rows), 1 + 2 * u64(kept_cols), opts.budget) or_return
	n_paths := len(demand.paths)
	oob_index := is_index_step && sel_rows == 0
	ans_per_row := 0
	for pk in picks {
		ans_per_row += int(pk.path_n)
	}
	if (ans_per_row > 0 && u64(sel_rows) > u64(max(int)) / u64(ans_per_row)) ||
	   (missing_cols > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_cols)) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_answers := ans_per_row if oob_index else sel_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := missing_name_bytes if sel_rows > 0 else 0
	if meta.num_rows < 0 || meta.num_rows > i64(max(int)) || meta.num_rows > i64(max(u32)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows_total := int(meta.num_rows)
	need_counts := u64(1 if nrows_total >= int(tape.MAX_CHILDREN) else 0)
	if opts.budget.memory > 0 {
		mem_est := u64(len(owned_src)) + total_nodes_u64 * size_of(tape.Node) + need_counts * size_of(tape.Child_Count) +
			u64(size_of(tape.Partial)) + u64(n_paths + 1) * size_of(u32) +
			u64(total_answers) * size_of(type_of(tape.Partial{}.answers[0])) + u64(total_kept) * size_of(type_of(tape.Partial{}.kept[0])) +
			u64(total_missing) * size_of(type_of(tape.Partial{}.missing[0])) + u64(total_mnames)
		if mem_est > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	total_nodes := int(total_nodes_u64)
	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, dups, allocator)
	if part_err != nil { return {}, part_err }
	defer if err != nil { free(partial, allocator) }

	if sel_rows > 0 && missing_name_bytes > 0 {
		for pk in picks {
			if pk.col_idx < 0 {
				copy(partial.names[pk.mname_lo:], pk.name)
			}
		}
	}

	counts: []tape.Child_Count
	if nrows_total >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, cerr }
		counts = ([^]tape.Child_Count)(raw_data(craw))[:1]
		counts[0] = {node = tape.ROOT, count = u32(nrows_total)}
	}
	defer if err != nil && raw_data(counts) != nil { free(raw_data(counts), allocator) }

	root_sp := u16(min(nrows_total, int(tape.MAX_CHILDREN)))
	if row_partial { root_sp |= tape.CONTAINER_PARTIAL }
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

	ncols_total := len(cols)
	in_schema_order := kept_cols == ncols_total
	if in_schema_order {
		seen_idx := 0
		for pk in picks {
			if pk.col_idx < 0 { continue }
			if pk.col_idx != seen_idx {
				in_schema_order = false
				break
			}
			seen_idx += 1
		}
	}
	row_partial_flag := tape.CONTAINER_PARTIAL if !in_schema_order else u16(0)
	row_sp := u16(min(ncols_total, int(tape.MAX_CHILDREN))) | row_partial_flag

	path_counts, pcerr := make([]u32, n_paths, allocator)
	if pcerr != nil { return {}, pcerr }
	defer delete(path_counts, allocator)
	ans_rows := u32(1) if oob_index else u32(sel_rows)
	build.init_partial_starts(demand, picks, ans_rows, partial, path_counts)

	if oob_index {
		build.fill_oob_missing(demand, picks, partial, path_counts)
	}

	w := 1
	kept_w := 0
	miss_w := 0
	all_single_path := missing_cols == 0 && !row_partial && kept_cols > 0 && kept_cols <= 32
	if all_single_path {
		for pk in picks {
			if pk.path_n != 1 {
				all_single_path = false
				break
			}
		}
	}
	if all_single_path {
		// Fast path: every demanded column exists, no partial row indexing, and each column maps to a single demand path.
		pk_keys: [32]tape.Node = ---
		pk_ans: [32][^]type_of(partial.answers[0]) = ---
		pk_cols: [32][^]tape.Node = ---
		for pk, j in picks {
			pk_keys[j] = key_nodes[pk.col_idx]
			p := demand.ends[pk.path_lo]
			pk_ans[j] = raw_data(partial.answers)[path_counts[p]:]
		}
		row_hdr := tape.Node{n = u32(1 + 2 * kept_cols), kind = .Object, role = .Value, spelling = row_sp}
		nodes_p := raw_data(nodes)
		out_row := 0
		#no_bounds_check for &drg in decoded_rgs {
			r_lo, r_hi := rg_row_range(plan, drg.start, drg.num_rows)
			for pk, j in picks {
				pk_cols[j] = raw_data(drg.cols[pk.col_idx])
			}
			for r := r_lo; r < r_hi; r += 1 {
				nodes_p[w] = row_hdr
				w += 1
				for j in 0 ..< kept_cols {
					nodes_p[w] = pk_keys[j]
					nodes_p[w + 1] = pk_cols[j][r]
					pk_ans[j][out_row] = {node = tape.Node_Index(w + 1), outcome = .Found}
					w += 2
				}
				out_row += 1
			}
		}
	} else {
		#no_bounds_check for &drg in decoded_rgs {
			r_lo, r_hi := rg_row_range(plan, drg.start, drg.num_rows)
			for r := r_lo; r < r_hi; r += 1 {
				row_node := tape.Node_Index(w)
				nodes[w] = {n = u32(1 + 2 * kept_cols), kind = .Object, role = .Value, spelling = row_sp}
				w += 1
				if row_partial {
					partial.kept[kept_w] = {node = row_node, index = u32(drg.start + i64(r))}
					kept_w += 1
				}
				for pk in picks {
					if pk.col_idx < 0 {
						partial.missing[miss_w] = {node = row_node, lo = pk.mname_lo, n = u32(len(pk.name))}
						miss_w += 1
						for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
							p := demand.ends[pi]
							partial.answers[path_counts[p]] = {node = row_node, outcome = .Missing}
							path_counts[p] += 1
						}
						continue
					}
					ci := pk.col_idx
					nodes[w] = key_nodes[ci]
					w += 1
					val_node := tape.Node_Index(w)
					nodes[w] = drg.cols[ci][r]
					w += 1
					for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
						p := demand.ends[pi]
						partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
						path_counts[p] += 1
					}
				}
			}
		}
	}

	flags := tape.Doc_Flags{.Owns_Src}
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = owned_src,
		nodes      = nodes,
		format     = f,
		partial    = partial,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(owned_src)),
		allocator  = allocator,
	}
	saw_date, scan_dates := decoded_rgs_date_state(decoded_rgs, true)
	mark_parquet_dates(&doc, cols_has_dates(cols), saw_date, scan_dates)
	return doc, nil
}
