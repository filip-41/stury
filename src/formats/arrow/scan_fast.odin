package arrow

import "base:runtime"
import "stury:lib/core/tape"

// Fast column-major flat-table demand projection for `scan` / `scan_with_stats`.

@(private, require_results)
is_fast_flat_demand :: proc "contextless" (demand: ^tape.Demand) -> bool {
	if demand == nil || len(demand.nodes) == 0 {
		return false
	}
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return false
	}
	re := demand.edges[root.edges]
	#partial switch _ in re.step {
	case tape.All, tape.Index, tape.Slice:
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
scan_fast_flat :: proc(
	backing: []u8,
	owns_src: bool,
	f: ^tape.Format,
	info: ^File_Info,
	col_offs: []Col_Offsets,
	bdata: []Batch_Data,
	batch_starts: []i64,
	name_spans: []Buf_Span,
	demand: ^tape.Demand,
	plan: Demand_Plan,
	opts: Options,
	schema_tolerated: bool,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	root := &demand.nodes[0]
	re := demand.edges[root.edges]
	row_partial := false
	#partial switch s in re.step {
	case tape.All:
		row_partial = s.limit > 0 && i64(s.limit) < info.num_rows
	case tape.Index, tape.Slice:
		row_partial = true
	}
	rn := &demand.nodes[re.to]

	Col_Pick :: struct {
		name:    string,
		col_idx: int,
		path_lo: u32,
		path_n:  u32,
	}
	picks, perr := alloc_slice(Col_Pick, int(rn.n_edges), allocator)
	if perr != nil {
		return {}, perr
	}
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
		for &fld, ci in info.schema.fields {
			if field_name_equals(&fld, cname) {
				found_ci = ci
				if dups == .First {
					break
				}
			}
		}
		picks[i] = {name = cname, col_idx = found_ci, path_lo = to.ends, path_n = to.n_ends}
		if found_ci >= 0 {
			kept_cols += 1
		} else {
			missing_cols += 1
			missing_name_bytes += len(cname)
		}
	}

	sel_rows_i64 := max(plan.row_hi - plan.row_lo, 0)
	if sel_rows_i64 > i64(max(int)) || info.num_rows > i64(max(int)) {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	sel_rows := int(sel_rows_i64)
	per_row_nodes := u64(1) + 2 * u64(kept_cols)
	if u64(sel_rows) > (u64(max(int)) / size_of(tape.Node) - 1) / per_row_nodes {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64 := 1 + u64(sel_rows) * per_row_nodes
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes {
		return {}, tape.Exceeded{at = 0, kind = .Nodes}
	}

	n_paths := len(demand.paths)
	_, is_index_step := re.step.(tape.Index)
	oob_index := is_index_step && sel_rows == 0
	ans_per_row := 0
	for pk in picks {
		ans_per_row += int(pk.path_n)
	}
	if (ans_per_row > 0 && u64(sel_rows) > u64(max(int)) / u64(ans_per_row)) ||
	   (missing_cols > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_cols)) ||
	   (missing_name_bytes > 0 && u64(sel_rows) > u64(max(int)) / u64(missing_name_bytes)) {
		return {}, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_answers := ans_per_row if oob_index else sel_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := sel_rows * missing_name_bytes

	nrows_total := int(info.num_rows)
	ncols_total := len(info.schema.fields)
	need_counts := (1 if nrows_total >= int(tape.MAX_CHILDREN) else 0) + (sel_rows if ncols_total >= int(tape.MAX_CHILDREN) else 0)
	if opts.budget.memory > 0 {
		p_dummy: tape.Partial
		need_mem := total_nodes_u64 * size_of(tape.Node) +
			u64(need_counts) * size_of(tape.Child_Count) +
			u64(total_answers) * size_of(p_dummy.answers[0]) +
			u64(total_kept) * size_of(p_dummy.kept[0]) +
			u64(total_missing) * size_of(p_dummy.missing[0]) +
			u64(total_mnames)
		if need_mem > opts.budget.memory {
			return {}, tape.Exceeded{at = 0, kind = .Memory}
		}
	}
	total_nodes := int(total_nodes_u64)

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil {
		free(raw_data(nodes), allocator)
	}

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, dups, allocator)
	if part_err != nil {
		return {}, part_err
	}
	defer if err != nil {
		free(partial, allocator)
	}

	counts: []tape.Child_Count
	if need_counts > 0 {
		craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			return {}, cerr
		}
		counts = ([^]tape.Child_Count)(raw_data(craw))[:need_counts]
		ci_w := 0
		if nrows_total >= int(tape.MAX_CHILDREN) {
			counts[ci_w] = {node = tape.ROOT, count = u32(nrows_total)}
			ci_w += 1
		}
		if ncols_total >= int(tape.MAX_CHILDREN) {
			for ri in 0 ..< sel_rows {
				counts[ci_w] = {node = tape.Node_Index(1 + ri * (1 + 2 * kept_cols)), count = u32(ncols_total)}
				ci_w += 1
			}
		}
	}
	defer if err != nil && raw_data(counts) != nil {
		free(raw_data(counts), allocator)
	}

	root_sp := u16(min(nrows_total, int(tape.MAX_CHILDREN)))
	if row_partial {
		root_sp |= tape.CONTAINER_PARTIAL
	}
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = root_sp}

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

	path_counts, pcerr := alloc_slice(u32, n_paths, allocator)
	if pcerr != nil {
		return {}, pcerr
	}
	defer delete(path_counts, allocator)
	ans_rows := u32(1) if oob_index else u32(sel_rows)
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			p := demand.ends[pi]
			path_counts[p] += ans_rows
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

	lax_utf8 := .Invalid_Utf8 in opts.tolerate
	tolerated := schema_tolerated
	steps := u64(0)
	max_steps := opts.budget.steps
	row_stride := 1 + 2 * kept_cols

	// Check whether every path is reached by at most one pick so `partial.answers` can be filled column-major.
	shared_path := false
	for p in 0 ..< n_paths {
		if partial.starts[p + 1] - partial.starts[p] > ans_rows {
			shared_path = true
			break
		}
	}

	w := 1
	kept_w := 0
	miss_w := 0
	mname_w := 0

	#no_bounds_check for &bd, bi in bdata {
		b_start := batch_starts[bi]
		r_lo := int(max(plan.row_lo - b_start, 0))
		r_hi := int(min(plan.row_hi - b_start, bd.length))
		if r_lo >= r_hi {
			continue
		}
		if max_steps > 0 {
			n_sel := u64(r_hi - r_lo)
			if n_sel > max_steps - steps {
				return {}, tape.Exceeded{at = 0, kind = .Steps}
			}
			steps += n_sel
		}
		for r_base := r_lo; r_base < r_hi; r_base += FLAT_CHUNK_ROWS {
			r_end := min(r_base + FLAT_CHUNK_ROWS, r_hi)
			chunk_n := r_end - r_base

			// 1. Row object headers (+ `partial.kept` if row-partial).
			p_hdr := raw_data(nodes)[w:]
			if !row_partial {
				for _ in 0 ..< chunk_n {
					p_hdr[0] = {n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
					p_hdr = p_hdr[row_stride:]
				}
			} else {
				rn_idx := w
				for r in r_base ..< r_end {
					p_hdr[0] = {n = u32(row_stride), kind = .Object, role = .Value, spelling = row_sp}
					partial.kept[kept_w] = {node = tape.Node_Index(rn_idx), index = u32(b_start + i64(r))}
					kept_w += 1
					rn_idx += row_stride
					p_hdr = p_hdr[row_stride:]
				}
			}

			// 2. Column-major keys and values for every kept pick.
			ki := 0
			for pk in picks {
				if pk.col_idx < 0 {
					continue
				}
				ci := pk.col_idx
				fld := &info.schema.fields[ci]
				klo, kn := field_name_span(fld, name_spans, col_offs[ci].node_lo)
				knode := tape.Node{lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
				p_key := raw_data(nodes)[w + 1 + 2 * ki:]
				for _ in 0 ..< chunk_n {
					p_key[0] = knode
					p_key = p_key[row_stride:]
				}
				tol, serr := fill_flat_column(backing, fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r_base, r_end, raw_data(nodes)[w + 2 + 2 * ki:], row_stride, lax_utf8)
				if serr != nil {
					return {}, serr
				}
				tolerated ||= tol
				ki += 1
			}

			// 3. Populate `partial.missing` (must be in row-node order) and `partial.answers`.
			if !shared_path && missing_cols == 0 {
				ki = 0
				for pk in picks {
					val_base := w + 2 + 2 * ki
					for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
						p := demand.ends[pi]
						aw := path_counts[p]
						vn := val_base
						for _ in 0 ..< chunk_n {
							partial.answers[aw] = {node = tape.Node_Index(vn), outcome = .Found}
							aw += 1
							vn += row_stride
						}
						path_counts[p] = aw
					}
					ki += 1
				}
			} else {
				rn_idx := w
				for _ in 0 ..< chunk_n {
					row_node := tape.Node_Index(rn_idx)
					ki = 0
					for pk in picks {
						if pk.col_idx < 0 {
							copy(partial.names[mname_w:], pk.name)
							partial.missing[miss_w] = {node = row_node, lo = u32(mname_w), n = u32(len(pk.name))}
							mname_w += len(pk.name)
							miss_w += 1
							for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
								p := demand.ends[pi]
								partial.answers[path_counts[p]] = {node = row_node, outcome = .Missing}
								path_counts[p] += 1
							}
							continue
						}
						val_node := tape.Node_Index(rn_idx + 2 + 2 * ki)
						for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
							p := demand.ends[pi]
							partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
							path_counts[p] += 1
						}
						ki += 1
					}
					rn_idx += row_stride
				}
			}
			w += chunk_n * row_stride
		}
	}

	flags: tape.Doc_Flags
	if owns_src { flags += {.Owns_Src} }
	if tolerated { flags += {.Tolerated} }
	doc = {
		src        = backing,
		nodes      = nodes,
		format     = f,
		partial    = partial,
		flags      = flags,
		counts     = counts,
		root_close = u64(len(backing)),
		allocator  = allocator,
	}
	return doc, nil
}
