package parquet

import "base:runtime"
import "stury:lib/core/tape"

// Fast direct partial document builder for depth-2 table projections and shared partial-row attachment
// for pruned flat/nested scans.

@(private, require_results)
attach_pruned_partial :: proc(
	full_doc: ^tape.Document,
	qdoc: ^tape.Document,
	ncols: int,
	total_rows: int,
	missing_names: []string,
	dups: tape.Duplicates,
	allocator: runtime.Allocator,
) -> tape.Error {
	// Mark column-pruned row objects partial with the full schema column count so `tape.length`,
	// `tape.member` (`.Not_Loaded` on pruned columns, `.Missing` on absent demanded names), and writers
	// uphold the partial-document contract. Walk via `tape.node_after` because `builder_dups` may have compacted `nodes`.
	pruned_sp := u16(min(ncols, int(tape.MAX_CHILDREN))) | tape.CONTAINER_PARTIAL
	row_count := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		full_doc.nodes[r_off].spelling = pruned_sp
		row_count += 1
	}
	if ncols >= int(tape.MAX_CHILDREN) {
		need_root := total_rows >= int(tape.MAX_CHILDREN)
		need_n := (1 if need_root else 0) + row_count
		craw, cerr := tape.alloc_exact(need_n * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return cerr }
		new_counts := ([^]tape.Child_Count)(raw_data(craw))[:need_n]
		ci := 0
		if need_root {
			new_counts[ci] = {node = tape.ROOT, count = u32(total_rows)}
			ci += 1
		}
		for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
			new_counts[ci] = {node = r_off, count = u32(ncols)}
			ci += 1
		}
		if raw_data(full_doc.counts) != nil {
			free(raw_data(full_doc.counts), allocator)
		}
		full_doc.counts = new_counts
	}

	if len(missing_names) == 0 || row_count == 0 {
		full_doc.partial = qdoc.partial
		qdoc.partial = nil
		return nil
	}

	old := qdoc.partial
	paths := max(len(old.starts) - 1, 0) if old != nil else 0
	old_answers := old.answers if old != nil else nil
	old_kept := old.kept if old != nil else nil
	old_missing := old.missing if old != nil else nil
	old_names := old.names if old != nil else nil
	use_dups := old.dups if old != nil else dups
	facts := old.facts if old != nil else true

	if u64(row_count) > u64(max(int)) / u64(len(missing_names)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	add_missing := row_count * len(missing_names)
	if add_missing > max(int) - len(old_missing) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}
	add_bytes := 0
	for m in missing_names {
		if len(m) > max(int) - add_bytes {
			return tape.Exceeded{at = 0, kind = .Memory}
		}
		add_bytes += len(m)
	}
	if add_bytes > max(int) - len(old_names) || u64(add_bytes) + u64(len(old_names)) > u64(max(u32)) {
		return tape.Exceeded{at = 0, kind = .Memory}
	}

	name_los, nlerr := make([]u32, len(missing_names), allocator)
	if nlerr != nil { return nlerr }
	defer delete(name_los, allocator)

	p, perr := tape.partial_block(
		paths,
		len(old_answers),
		len(old_kept),
		add_missing + len(old_missing),
		add_bytes + len(old_names),
		use_dups,
		allocator,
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
		name_los[i] = u32(nw)
		copy(p.names[nw:], m)
		nw += len(m)
	}
	if len(old_names) > 0 {
		copy(p.names[nw:], old_names)
	}

	oi := 0
	mw := 0
	for r_off := tape.Node_Index(1); int(r_off) < len(full_doc.nodes); r_off = tape.node_after(full_doc, r_off) {
		for oi < len(old_missing) && old_missing[oi].node < r_off {
			om := old_missing[oi]
			p.missing[mw] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			mw += 1
			oi += 1
		}
		for m, i in missing_names {
			p.missing[mw] = {node = r_off, lo = name_los[i], n = u32(len(m))}
			mw += 1
		}
	}
	for oi < len(old_missing) {
		om := old_missing[oi]
		p.missing[mw] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
		mw += 1
		oi += 1
	}

	full_doc.partial = p
	return nil
}

@(private, require_results)
can_use_partial_fast :: proc "contextless" (
	demand: ^tape.Demand,
	ncols: int,
	dups: tape.Duplicates,
	has_filter: bool,
) -> bool {
	if demand == nil || demand.deep || demand.limited || demand.facts || dups == .All || ncols >= int(tape.MAX_CHILDREN) {
		return false
	}
	if len(demand.nodes) == 0 { return false }
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return false
	}
	re := demand.edges[root.edges]
	#partial switch s in re.step {
	case tape.All:
		if has_filter && s.limit > 0 { return false }
	case tape.Index, tape.Slice:
		if has_filter { return false }
	case:
		return false
	}
	rn := &demand.nodes[re.to]
	if rn.n_ends != 0 || rn.descend != 0 || rn.n_edges == 0 || rn.n_edges != rn.names {
		return false
	}
	for cei in rn.edges ..< rn.edges + rn.n_edges {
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
	plan: Demand_Plan,
	has_filter: bool,
	opts: Options,
	tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, used: bool, err: tape.Error) {
	if len(cols) >= int(tape.MAX_CHILDREN) {
		return {}, false, nil
	}
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return {}, false, nil
	}
	re := demand.edges[root.edges]
	row_partial := false
	is_index_step := false
	#partial switch s in re.step {
	case tape.All:
		if has_filter {
			if s.limit > 0 { return {}, false, nil }
			row_partial = false
		} else {
			row_partial = s.limit > 0 && i64(s.limit) < meta.num_rows
		}
	case tape.Index:
		if has_filter { return {}, false, nil }
		row_partial = true
		is_index_step = true
	case tape.Slice:
		if has_filter { return {}, false, nil }
		row_partial = true
	case:
		return {}, false, nil
	}
	rn := &demand.nodes[re.to]
	if rn.n_ends != 0 || rn.descend != 0 || rn.n_edges == 0 || rn.n_edges != rn.names {
		return {}, false, nil
	}
	for cei in rn.edges ..< rn.edges + rn.n_edges {
		to := &demand.nodes[demand.edges[cei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return {}, false, nil
		}
		if .Keys in to.flags || .Whole not_in to.flags {
			return {}, false, nil
		}
	}

	Col_Pick :: struct {
		name:      string,
		col_idx:   int,
		path_lo:   u32,
		path_n:    u32,
		mname_lo:  u32,
	}
	picks, perr := make([]Col_Pick, int(rn.n_edges), allocator)
	if perr != nil { return {}, true, perr }
	defer delete(picks, allocator)

	dups := tape.read_dups(f, opts.dups)
	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	for i in 0 ..< int(rn.n_edges) {
		ce := demand.edges[rn.edges + u32(i)]
		cname_step, is_name := ce.step.(tape.Name)
		if !is_name { return {}, false, nil }
		cname := string(cname_step)
		to := &demand.nodes[ce.to]
		found_ci := -1
		for &se, ci in cols {
			if name_equals(se.name, se.name_invalid_utf8, cname) {
				found_ci = ci
				if dups == .First { break }
			}
		}
		mname_lo := u32(0)
		if found_ci >= 0 {
			kept_cols += 1
		} else {
			if len(cname) > max(int) - missing_name_bytes || u64(missing_name_bytes) + u64(len(cname)) > u64(max(u32)) {
				return {}, true, tape.Exceeded{at = 0, kind = .Memory}
			}
			mname_lo = u32(missing_name_bytes)
			missing_cols += 1
			missing_name_bytes += len(cname)
		}
		picks[i] = {name = cname, col_idx = found_ci, path_lo = to.ends, path_n = to.n_ends, mname_lo = mname_lo}
	}

	row_stride := u64(1 + 2 * kept_cols)
	if u64(sel_rows) > max(u64) / row_stride - 1 {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64 := 1 + u64(sel_rows) * row_stride
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && u64(len(owned_src)) + total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_nodes := int(total_nodes_u64)
	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil { return {}, true, nerr }
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil { free(raw_data(nodes), allocator) }

	n_paths := len(demand.paths)
	oob_index := is_index_step && sel_rows == 0
	ans_per_row := 0
	for pk in picks {
		ans_per_row += int(pk.path_n)
	}
	if (ans_per_row > 0 && u64(sel_rows) > u64(max(int)) / u64(ans_per_row)) ||
	   (missing_cols > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_cols)) {
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_answers := ans_per_row if oob_index else sel_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := missing_name_bytes if sel_rows > 0 else 0

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, dups, allocator)
	if part_err != nil { return {}, true, part_err }
	defer if err != nil { free(partial, allocator) }

	if sel_rows > 0 && missing_name_bytes > 0 {
		for pk in picks {
			if pk.col_idx < 0 {
				copy(partial.names[pk.mname_lo:], pk.name)
			}
		}
	}

	if !has_filter && (meta.num_rows < 0 || meta.num_rows > i64(max(int)) || meta.num_rows > i64(max(u32))) {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows_total := sel_rows if has_filter else int(meta.num_rows)
	counts: []tape.Child_Count
	if nrows_total >= int(tape.MAX_CHILDREN) {
		craw, cerr := tape.alloc_exact(size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil { return {}, true, cerr }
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
	if pcerr != nil { return {}, true, pcerr }
	defer delete(path_counts, allocator)
	ans_rows := u32(1) if oob_index else u32(sel_rows)
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += ans_rows
		}
	}
	acc := u32(0)
	for p in 0 ..< n_paths {
		partial.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial.starts[p]
	}
	partial.starts[n_paths] = acc

	if oob_index {
		for pk in picks {
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
		}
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
			r_lo := int(max(plan.row_lo - drg.start, 0))
			r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
			for pk, j in picks {
				pk_cols[j] = raw_data(drg.cols[pk.col_idx])
			}
			if drg.row_mask == nil {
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
			} else {
				rmask := raw_data(drg.row_mask)
				for r := r_lo; r < r_hi; r += 1 {
					if !rmask[r] { continue }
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
		}
	} else {
		#no_bounds_check for &drg in decoded_rgs {
			r_lo := int(max(plan.row_lo - drg.start, 0))
			r_hi := int(min(plan.row_hi - drg.start, i64(drg.num_rows)))
			for r := r_lo; r < r_hi; r += 1 {
				if drg.row_mask != nil && !drg.row_mask[r] { continue }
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
	return doc, true, nil
}
