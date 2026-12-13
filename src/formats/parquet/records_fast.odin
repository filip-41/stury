package parquet

import "base:runtime"
import "stury:lib/core/tape"

// Fast direct flat-row projection for `records_scan`: pre-resolves demanded columns and builds a
// single reusable `tape.Partial` template per batch, emitting projected row documents directly into
// `balloc` without invoking `build.builder_dups` or `build.query` per row.

@(private, require_results)
can_fast_project_flat_row :: proc "contextless" (
	demand: ^tape.Demand,
	ncols_total: int,
	dups: tape.Duplicates,
) -> bool {
	if demand.deep || demand.limited || demand.facts || dups == .All || ncols_total >= int(tape.MAX_CHILDREN) {
		return false
	}
	if len(demand.nodes) == 0 { return false }
	droot := &demand.nodes[0]
	if droot.n_ends != 0 || droot.descend != 0 || droot.n_edges == 0 || droot.n_edges != droot.names {
		return false
	}
	for ei in droot.edges ..< droot.edges + droot.n_edges {
		if _, is_name := demand.edges[ei].step.(tape.Name); !is_name {
			return false
		}
		to := &demand.nodes[demand.edges[ei].to]
		if to.n_edges != 0 || to.descend != 0 || to.n_ends == 0 {
			return false
		}
		if .Keys in to.flags || .Whole not_in to.flags {
			return false
		}
	}
	return true
}

@(private = "file")
Flat_Row_Pick :: struct {
	col_idx:  int,
	name:     string,
	path_lo:  u32,
	path_n:   u32,
	mname_lo: u32,
}

@(private, require_results)
records_scan_flat_fast :: proc(
	r: ^Records,
	f: ^tape.Format,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	limit: int,
	ncols_total: int,
	keep_cols: []bool,
	all_cols: bool,
	dups: tape.Duplicates,
	max_nodes: u64,
	balloc: runtime.Allocator,
) -> int {
	return records_scan_flat_fast_impl(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc, nil, false, false)
}

@(private, require_results)
records_scan_flat_fast_filtered :: #force_no_inline proc(
	r: ^Records,
	f: ^tape.Format,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	limit: int,
	ncols_total: int,
	keep_cols: []bool,
	all_cols: bool,
	dups: tape.Duplicates,
	max_nodes: u64,
	balloc: runtime.Allocator,
	active_preds: []Resolved_Pred,
	filter_rows: bool,
) -> int {
	return records_scan_flat_fast_impl(r, f, demand, out, docs, limit, ncols_total, keep_cols, all_cols, dups, max_nodes, balloc, active_preds, filter_rows, true)
}

@(private = "file", require_results)
records_scan_flat_fast_impl :: #force_inline proc(
	r: ^Records,
	f: ^tape.Format,
	demand: ^tape.Demand,
	out: []tape.Record,
	docs: []tape.Document,
	limit: int,
	ncols_total: int,
	keep_cols: []bool,
	all_cols: bool,
	dups: tape.Duplicates,
	max_nodes: u64,
	balloc: runtime.Allocator,
	active_preds: []Resolved_Pred,
	filter_rows: bool,
	$USE_FILTER: bool,
) -> int {
	droot := &demand.nodes[0]
	n_edges := int(droot.n_edges)
	stack_picks: [32]Flat_Row_Pick = ---
	heap_picks: []Flat_Row_Pick
	picks: []Flat_Row_Pick
	if n_edges <= len(stack_picks) {
		picks = stack_picks[:n_edges]
	} else {
		hp, perr := make([]Flat_Row_Pick, n_edges, r.alloc)
		if perr != nil {
			r.err, r.at = perr, .Done
			return 0
		}
		heap_picks = hp
		picks = hp
	}
	defer delete(heap_picks, r.alloc)

	schema_root := &r.tree.nodes[r.tree.root]
	kept_picks := 0
	missing_picks := 0
	missing_name_bytes := 0
	total_answers := 0
	for i in 0 ..< n_edges {
		e := demand.edges[droot.edges + u32(i)]
		sname := string(e.step.(tape.Name))
		to := &demand.nodes[e.to]
		found_ci := -1
		for cidx, ci in schema_root.children {
			sn := &r.tree.nodes[cidx]
			if name_equals(sn.name, sn.name_invalid_utf8, sname) {
				found_ci = ci
				break
			}
		}
		mlo := u32(0)
		if found_ci >= 0 {
			kept_picks += 1
		} else {
			mlo = u32(missing_name_bytes)
			missing_picks += 1
			missing_name_bytes += len(sname)
		}
		total_answers += int(to.n_ends)
		picks[i] = {
			col_idx  = found_ci,
			name     = sname,
			path_lo  = to.ends,
			path_n   = to.n_ends,
			mname_lo = mlo,
		}
	}

	// Order kept picks in ascending schema column order to match `build.query`'s document-order emission.
	stack_kept: [32]int = ---
	heap_kept: []int
	kept_order: []int
	if kept_picks <= len(stack_kept) {
		kept_order = stack_kept[:kept_picks]
	} else {
		hk, kerr := make([]int, kept_picks, r.alloc)
		if kerr != nil {
			r.err, r.at = kerr, .Done
			return 0
		}
		heap_kept = hk
		kept_order = hk
	}
	defer delete(heap_kept, r.alloc)

	ko := 0
	for pk, pi in picks {
		if pk.col_idx >= 0 {
			kept_order[ko] = pi
			ko += 1
		}
	}
	for i in 1 ..< kept_picks {
		key := kept_order[i]
		kc := picks[key].col_idx
		j := i - 1
		for j >= 0 && picks[kept_order[j]].col_idx > kc {
			kept_order[j + 1] = kept_order[j]
			j -= 1
		}
		kept_order[j + 1] = key
	}

	stride := 1 + 2 * kept_picks
	if u64(stride) > max_nodes {
		r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
		return 0
	}

	// Build one shared `tape.Partial` template in `balloc` for all rows in this batch (offsets are schema-constant).
	n_paths := len(demand.paths)
	partial_tmpl, pberr := tape.partial_block(n_paths, total_answers, 0, missing_picks, missing_name_bytes, dups, balloc)
	if pberr != nil {
		r.err, r.at = pberr, .Done
		return 0
	}
	stack_pc: [32]u32 = ---
	heap_pc: []u32
	path_counts: []u32
	if n_paths <= len(stack_pc) {
		path_counts = stack_pc[:n_paths]
		runtime.mem_zero(raw_data(path_counts), n_paths * size_of(u32))
	} else {
		hpc, pcerr := make([]u32, n_paths, r.alloc)
		if pcerr != nil {
			r.err, r.at = pcerr, .Done
			return 0
		}
		heap_pc = hpc
		path_counts = hpc
	}
	defer delete(heap_pc, r.alloc)

	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += 1
		}
	}
	acc := u32(0)
	for p in 0 ..< n_paths {
		partial_tmpl.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial_tmpl.starts[p]
	}
	partial_tmpl.starts[n_paths] = acc

	mw := 0
	for pk in picks {
		if pk.col_idx < 0 {
			copy(partial_tmpl.names[pk.mname_lo:], pk.name)
			partial_tmpl.missing[mw] = {node = tape.ROOT, lo = pk.mname_lo, n = u32(len(pk.name))}
			mw += 1
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial_tmpl.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
		}
	}
	for pi, slot in kept_order {
		pk := picks[pi]
		val_node := tape.Node_Index(2 + 2 * slot)
		for epi in pk.path_lo ..< pk.path_lo + pk.path_n {
			p := demand.ends[epi]
			partial_tmpl.answers[path_counts[p]] = {node = val_node, outcome = .Found}
			path_counts[p] += 1
		}
	}

	row_sp := u16(ncols_total)
	if kept_picks < ncols_total {
		row_sp |= tape.CONTAINER_PARTIAL
	}
	root_hdr := tape.Node{n = u32(stride), kind = .Object, role = .Value, spelling = row_sp}

	stack_keys: [32]tape.Node = ---
	heap_keys: []tape.Node
	pick_keys: []tape.Node
	stack_cols: [32][^]tape.Node = ---
	heap_cols: [][^]tape.Node
	pick_cols: [][^]tape.Node
	stack_dated: [32]int = ---
	heap_dated: []int
	dated_slots: []int
	if kept_picks <= len(stack_keys) {
		pick_keys = stack_keys[:kept_picks]
		pick_cols = stack_cols[:kept_picks]
		dated_slots = stack_dated[:kept_picks]
	} else {
		hk, kerr := make([]tape.Node, kept_picks, r.alloc)
		if kerr != nil {
			r.err, r.at = kerr, .Done
			return 0
		}
		heap_keys = hk
		pick_keys = hk
		hc, cerr := make([][^]tape.Node, kept_picks, r.alloc)
		if cerr != nil {
			delete(heap_keys, r.alloc)
			r.err, r.at = cerr, .Done
			return 0
		}
		heap_cols = hc
		pick_cols = hc
		hd, derr := make([]int, kept_picks, r.alloc)
		if derr != nil {
			delete(heap_cols, r.alloc)
			delete(heap_keys, r.alloc)
			r.err, r.at = derr, .Done
			return 0
		}
		heap_dated = hd
		dated_slots = hd
	}
	defer delete(heap_keys, r.alloc)
	defer delete(heap_cols, r.alloc)
	defer delete(heap_dated, r.alloc)

	has_dates := tree_has_dates(&r.tree)

	filled := 0
	for filled < limit && r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		rg_rows := int(rg.num_rows)
		if r.row_in_rg >= rg_rows {
			r.rg_idx += 1
			r.row_in_rg = 0
			continue
		}
		when USE_FILTER {
			if r.row_in_rg == 0 && len(active_preds) > 0 && !resolved_rg_may_match(rg, &r.tree, active_preds, .Invalid_Utf8 in r.opts.tolerate) {
				r.bytes_pruned += u64(max(rg.total_compressed_size, 0))
				r.rg_idx += 1
				continue
			}
		}
		if r.loaded_rg != r.rg_idx {
			if !records_load_rg(r, r.rg_idx, filled > 0, keep_cols, all_cols) {
				return filled
			}
		}
		if u64(1 + 2 * r.cur_kept_count) > max_nodes {
			r.err, r.at = tape.Exceeded{at = 0, kind = .Nodes}, .Done
			return filled
		}

		dated_n := 0
		for pi, slot in kept_order {
			ci := picks[pi].col_idx
			cidx := schema_root.children[ci]
			ns := r.cur_names[cidx]
			pick_keys[slot] = {
				lo       = ns.lo,
				n        = ns.n,
				kind     = .String,
				role     = .Key,
				spelling = key_spelling_for(r.tree.nodes[cidx].name_invalid_utf8),
			}
			pick_cols[slot] = raw_data(r.cur_flat_cols[ci])
			if r.cur_saw_date && is_dated_col(r.tree.leaves[ci].elem) {
				dated_slots[dated_n] = slot
				dated_n += 1
			}
		}

		do_filter := false
		when USE_FILTER {
			do_filter = filter_rows
		}
		if !do_filter {
			take := min(limit - filled, rg_rows - r.row_in_rg)
			nodes_raw, nerr := tape.alloc_exact(take * stride * size_of(tape.Node), align_of(tape.Node), balloc)
			if nerr != nil {
				r.err, r.at = nerr, .Done
				return filled
			}
			nodes_all := ([^]tape.Node)(raw_data(nodes_raw))[:take * stride]

			flags: tape.Doc_Flags
			if r.cur_tolerated || r.schema_tolerated { flags += {.Tolerated} }
			if has_dates { flags += {.Dates} }
			lo := u64(max(rg.file_offset, 0))
			hi := lo + u64(max(rg.total_compressed_size, 0))
			rec := tape.Record{lo = lo, hi = hi}
			slab := r.cur_slab
			root_close := u64(len(slab))
			base_row := r.row_in_rg

			#no_bounds_check for k in 0 ..< take {
				row := base_row + k
				rn := nodes_all[k * stride:][:stride]
				rn[0] = root_hdr
				w := 1
				for slot in 0 ..< kept_picks {
					rn[w] = pick_keys[slot]
					rn[w + 1] = pick_cols[slot][row]
					w += 2
				}
				row_present: tape.Facts
				if dated_n > 0 {
					for dslot in dated_slots[:dated_n] {
						if pick_cols[dslot][row].kind == .String {
							row_present = {.Tag}
							break
						}
					}
				}
				docs[filled + k] = {
					src        = slab,
					nodes      = rn,
					format     = f,
					partial    = partial_tmpl,
					present    = row_present,
					flags      = flags,
					root_close = root_close,
					allocator  = balloc,
				}
				out[filled + k] = rec
			}

			filled += take
			r.row_in_rg += take
			r.index += u64(take)
		} else {
			when USE_FILTER {
				slab := r.cur_slab
				root_close := u64(len(slab))
				flags: tape.Doc_Flags
				if r.cur_tolerated || r.schema_tolerated { flags += {.Tolerated} }
				if has_dates { flags += {.Dates} }
				lo := u64(max(rg.file_offset, 0))
				hi := lo + u64(max(rg.total_compressed_size, 0))
				rec := tape.Record{lo = lo, hi = hi}
				want := min(limit - filled, 256)
				match_rows: [256]int = ---
				m_cnt := 0
				row := r.row_in_rg
				#no_bounds_check for row < rg_rows && m_cnt < want {
					ok_row := true
					for rp in active_preds {
						if !tape.col_cell_matches_pred(slab, r.cur_flat_cols[rp.col_idx][row], rp.pred, number_value) {
							ok_row = false
							break
						}
					}
					if ok_row {
						match_rows[m_cnt] = row
						m_cnt += 1
					}
					row += 1
				}
				scanned := row - r.row_in_rg
				r.row_in_rg = row
				r.index += u64(scanned)
				if m_cnt == 0 {
					continue
				}
				nodes_raw, nerr := tape.alloc_exact(m_cnt * stride * size_of(tape.Node), align_of(tape.Node), balloc)
				if nerr != nil {
					r.err, r.at = nerr, .Done
					return filled
				}
				nodes_all := ([^]tape.Node)(raw_data(nodes_raw))[:m_cnt * stride]
				#no_bounds_check for k in 0 ..< m_cnt {
					mrow := match_rows[k]
					rn := nodes_all[k * stride:][:stride]
					rn[0] = root_hdr
					w := 1
					for slot in 0 ..< kept_picks {
						rn[w] = pick_keys[slot]
						rn[w + 1] = pick_cols[slot][mrow]
						w += 2
					}
					row_present: tape.Facts
					if dated_n > 0 {
						for dslot in dated_slots[:dated_n] {
							if pick_cols[dslot][mrow].kind == .String {
								row_present = {.Tag}
								break
							}
						}
					}
					docs[filled + k] = {
						src        = slab,
						nodes      = rn,
						format     = f,
						partial    = partial_tmpl,
						present    = row_present,
						flags      = flags,
						root_close = root_close,
						allocator  = balloc,
					}
					out[filled + k] = rec
				}
				filled += m_cnt
			}
		}
	}

	if r.rg_idx >= r.rg_end {
		r.at = .Done
	}
	return filled
}

// Decoded flat RowGroup column view borrowed from `Records` until the next call or `tape.destroy_records`.
Flat_RG_View :: struct {
	slab:      []u8,
	cols:      [][]tape.Node, // one slice per requested `col_names` entry (`nil` when column is absent)
	num_rows:  int,
	tolerated: bool,
	format:    ^tape.Format,
}

// Advances `r` by one flat RowGroup, decoding only `col_names` (and any `r.filter` columns) directly into `out_cols`.
// Returns `supported = false` when the schema is nested, has duplicate columns, or uses a step budget (caller falls back to `records_scan`).
// Returns `has_rg = false` when `r` reaches the end of its RowGroup range or encounters an error (`r.err`).
@(require_results)
records_next_flat_rg :: proc(
	r: ^Records,
	col_names: []string,
	out_cols: [][]tape.Node,
	allocator := context.allocator,
) -> (view: Flat_RG_View, has_rg: bool, supported: bool) {
	if !records_ensure_init(r, allocator) {
		return {}, false, true
	}
	if !r.tree.is_flat || r.has_dup_cols || r.opts.budget.steps != 0 {
		return {}, false, false
	}
	if len(out_cols) < len(col_names) {
		return {}, false, false
	}
	ncols := len(r.tree.nodes[r.tree.root].children)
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
	schema_root := &r.tree.nodes[r.tree.root]
	all_cols := ncols == 0
	for name in col_names {
		for cidx, ci in schema_root.children {
			sn := &r.tree.nodes[cidx]
			if name_equals(sn.name, sn.name_invalid_utf8, name) {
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

	pred_buf: [MAX_PUSHED_PREDS]Resolved_Pred = ---
	n_preds := 0
	if r.filter != nil && len(r.filter.preds) > 0 {
		always_false: bool
		n_preds, always_false = resolve_stat_preds(&r.tree, r.filter, r.has_dup_cols, pred_buf[:])
		if always_false {
			r.rg_idx = r.rg_end
			r.at = .Done
			return {}, false, true
		}
	}
	active_preds := pred_buf[:n_preds]

	for r.rg_idx < r.rg_end {
		rg := &r.meta.row_groups[r.rg_idx]
		if rg.num_rows == 0 {
			r.rg_idx += 1
			continue
		}
		if n_preds > 0 && !resolved_rg_may_match(rg, &r.tree, active_preds, .Invalid_Utf8 in r.opts.tolerate) {
			r.bytes_pruned += u64(max(rg.total_compressed_size, 0))
			r.rg_idx += 1
			continue
		}
		if !records_load_rg(r, r.rg_idx, false, keep_cols, all_cols) {
			return {}, false, true
		}
		for name, i in col_names {
			out_cols[i] = nil
			for cidx, ci in schema_root.children {
				sn := &r.tree.nodes[cidx]
				if name_equals(sn.name, sn.name_invalid_utf8, name) {
					out_cols[i] = r.cur_flat_cols[ci]
					break
				}
			}
		}
		r.rg_idx += 1
		r.row_in_rg = 0
		r.index += u64(rg.num_rows)
		if r.rg_idx >= r.rg_end {
			r.at = .Done
		}
		return {
			slab      = r.cur_slab,
			cols      = out_cols[:len(col_names)],
			num_rows  = int(rg.num_rows),
			tolerated = r.cur_tolerated || r.schema_tolerated,
			format    = &FORMATS[r.spec],
		}, true, true
	}
	r.at = .Done
	return {}, false, true
}
