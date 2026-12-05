package arrow

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Demand-driven column-pruned and batch-skipping `scan` / `scan_with_stats` for Apache Arrow IPC.

// Diagnostic counters populated by `scan_with_stats` for inspecting column pruning and batch skipping.
Scan_Stats :: struct {
	columns_total: int,
	columns_read:  int,
	batches_total: int,
	batches_read:  int,
	rows_total:    i64,
	rows_read:     i64,
	bytes_touched: u64,
}

@(private)
Demand_Plan :: struct {
	all_cols: bool,
	all_rows: bool,
	row_lo:   i64,
	row_hi:   i64,
}

// Analyzes `demand` against `schema` to determine which columns and row ranges can be skipped completely.
@(private)
analyze_demand :: proc(
	demand: ^tape.Demand,
	schema: ^Schema,
	total_rows: i64,
	keep_cols: []bool,
) -> (plan: Demand_Plan) {
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		plan.all_cols = true
		plan.all_rows = true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 || root.n_edges == 0 {
		plan.all_cols = true
		plan.all_rows = true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}

	plan.row_lo = total_rows
	plan.row_hi = 0

	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		switch s in e.step {
		case tape.All:
			if s.limit > 0 {
				plan.row_lo = min(plan.row_lo, 0)
				plan.row_hi = max(plan.row_hi, min(i64(s.limit), total_rows))
			} else {
				plan.all_rows = true
			}
		case tape.Index:
			idx, ok := tape.index_in(i64(s), u64(total_rows))
			if ok {
				plan.row_lo = min(plan.row_lo, i64(idx))
				plan.row_hi = max(plan.row_hi, i64(idx) + 1)
			}
		case tape.Slice:
			lo := i64(s.lo)
			if lo < 0 { lo = max(total_rows + lo, 0) }
			hi := total_rows
			if h, has_hi := s.hi.?; has_hi {
				hi = i64(h)
				if hi < 0 { hi = max(total_rows + hi, 0) }
			}
			hi = min(hi, total_rows)
			if s.limit > 0 && hi > lo {
				hi = min(hi, lo + i64(s.limit))
			}
			if lo < hi {
				plan.row_lo = min(plan.row_lo, lo)
				plan.row_hi = max(plan.row_hi, hi)
			}
		case tape.Name, tape.Descend:
			plan.all_rows = true
			plan.all_cols = true
		}

		row_node := &demand.nodes[e.to]
		if row_node.n_ends > 0 || row_node.descend != 0 {
			plan.all_cols = true
		} else {
			for &fld, ci in schema.fields {
				if fld.name_invalid_utf8 {
					keep_cols[ci] = true
				}
			}
			for cei in row_node.edges ..< row_node.edges + row_node.n_edges {
				ce := demand.edges[cei]
				if name, is_name := ce.step.(tape.Name); is_name {
					for &fld, ci in schema.fields {
						if field_name_equals(&fld, string(name)) {
							keep_cols[ci] = true
						}
					}
				} else {
					plan.all_cols = true
				}
			}
		}
	}

	if plan.all_cols {
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
	}
	if plan.all_rows {
		plan.row_lo = 0
		plan.row_hi = total_rows
	} else if plan.row_lo > plan.row_hi {
		plan.row_lo = 0
		plan.row_hi = 0
	}
	return plan
}

// Demand-driven column-pruned scan returning a `tape.Document` with `Partial` metadata.
@(require_results)
scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	allocator := context.allocator,
) -> (tape.Document, tape.Error) {
	return scan_with_stats(src, demand, spec, read, opts, nil, allocator)
}

// Like `scan`, additionally populating `stats` (if non-nil) with exact column/batch pruning & bytes-touched metrics.
@(require_results)
scan_with_stats :: proc(
	src: []u8,
	demand: ^tape.Demand,
	spec := Spec.File,
	read := tape.Read_Options{},
	opts := Options{},
	stats: ^Scan_Stats = nil,
	allocator := context.allocator,
) -> (doc: tape.Document, err: tape.Error) {
	if stats != nil {
		stats^ = {}
	}
	if spec > max(Spec) {
		return {}, tape.Bad_Option{"spec"}
	}
	f := &FORMATS[spec]
	if e := tape.options_refused(f, opts); e != nil {
		return {}, e
	}
	if !tape.path_dups(f, opts) {
		return {}, tape.Bad_Option{"dups"}
	}
	if demand == nil {
		return {}, tape.Bad_Option{"demand"}
	}
	if demand.deep_back {
		return {}, tape.Bad_Option{"path"}
	}
	if opts.pieces != nil {
		return {}, tape.Bad_Option{"pieces"}
	}

	info := parse_metadata(src, spec, allocator, tape.read_depth(opts), opts.budget) or_return
	defer destroy_file_info(&info)

	schema_tolerated := false
	check_fields_utf8(info.schema.fields, .Invalid_Utf8 in opts.tolerate, &schema_tolerated) or_return
	if opts.dups == .Refuse {
		if dup_at, has_dup := find_duplicate_column(&info.schema); has_dup {
			return {}, fault_at(dup_at, .Duplicate_Column)
		}
	}

	ncols := len(info.schema.fields)
	keep_cols, kerr := make([]bool, ncols, allocator)
	if kerr != nil {
		return {}, kerr
	}
	defer delete(keep_cols, allocator)

	plan := analyze_demand(demand, &info.schema, info.num_rows, keep_cols)
	kept_count := 0
	for k in keep_cols {
		if k { kept_count += 1 }
	}

	batch_lo, batch_hi := len(info.batches), 0
	batch_starts, bserr := make([]i64, len(info.batches), allocator)
	if bserr != nil {
		return {}, bserr
	}
	defer delete(batch_starts, allocator)
	cur_row := i64(0)
	for &rb, bi in info.batches {
		batch_starts[bi] = cur_row
		b_end := cur_row + rb.length
		if b_end > plan.row_lo && cur_row < plan.row_hi {
			if bi < batch_lo { batch_lo = bi }
			if bi + 1 > batch_hi { batch_hi = bi + 1 }
		}
		cur_row = b_end
	}
	if batch_lo >= batch_hi {
		batch_lo, batch_hi = 0, 0
	}

	if stats != nil {
		stats.columns_total = ncols
		stats.columns_read = kept_count
		stats.batches_total = len(info.batches)
		stats.batches_read = batch_hi - batch_lo
		stats.rows_total = info.num_rows
		stats.rows_read = max(plan.row_hi - plan.row_lo, 0)
	}

	dups := tape.read_dups(f, opts.dups)
	use_fast := !info.schema.has_nested && !demand.deep && !demand.limited && !demand.facts && dups != .All && is_fast_flat_demand(demand)
	if use_fast {
		col_offs := compute_col_offsets(&info.schema, allocator) or_return
		defer delete(col_offs, allocator)

		lax_utf8 := .Invalid_Utf8 in opts.tolerate
		backing, owns_src, bdata, name_spans := prepare_batches(src, &info, col_offs, keep_cols, batch_lo, batch_hi, opts.budget, allocator, stats, check_utf8 = !lax_utf8, lax_utf8 = lax_utf8, dups = opts.dups) or_return
		defer {
			for bd in bdata {
				delete(bd.bufs, allocator)
			}
			delete(bdata, allocator)
			delete(name_spans, allocator)
			if err != nil && owns_src && raw_data(backing) != nil {
				free(raw_data(backing), allocator)
			}
		}
		if fast_doc, used, ferr := scan_fast_flat(backing, owns_src, f, &info, col_offs, bdata, batch_starts[batch_lo:batch_hi], name_spans, demand, plan, opts, schema_tolerated, allocator); used {
			return fast_doc, ferr
		}
		if owns_src && raw_data(backing) != nil {
			free(raw_data(backing), allocator)
		}
	}

	if stats != nil {
		col_offs, coerr := compute_col_offsets(&info.schema, allocator)
		if coerr == nil {
			defer delete(col_offs, allocator)
			stats.batches_read = len(info.batches)
			stats.rows_read = info.num_rows
			stats.bytes_touched = 0
			for &rb in info.batches {
				for ci in 0 ..< ncols {
					if !keep_cols[ci] { continue }
					co := col_offs[ci]
					for k in co.buf_lo ..< co.buf_lo + co.buf_n {
						stats.bytes_touched += u64(rb.buffers[k].length)
					}
				}
			}
		}
	}
	switch spec {
	case .File:
		return scan_via_read_scan(src, demand, .File, read, opts, allocator)
	case .Stream:
		return scan_via_read_scan(src, demand, .Stream, read, opts, allocator)
	}
	return {}, tape.Bad_Option{"spec"}
}

@(private = "file", require_results)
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
) -> (doc: tape.Document, used: bool, err: tape.Error) {
	root := &demand.nodes[0]
	if root.n_edges != 1 || root.n_ends != 0 || root.descend != 0 {
		return {}, false, nil
	}
	re := demand.edges[root.edges]
	row_partial := false
	#partial switch s in re.step {
	case tape.All:
		row_partial = s.limit > 0 && i64(s.limit) < info.num_rows
	case tape.Index, tape.Slice:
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
		name:    string,
		col_idx: int,
		path_lo: u32,
		path_n:  u32,
	}
	picks, perr := make([]Col_Pick, int(rn.n_edges), allocator)
	if perr != nil {
		return {}, true, perr
	}
	defer delete(picks, allocator)

	dups := tape.read_dups(f, opts.dups)
	kept_cols := 0
	missing_cols := 0
	missing_name_bytes := 0
	for i in 0 ..< int(rn.n_edges) {
		ce := demand.edges[rn.edges + u32(i)]
		cname_step, is_name := ce.step.(tape.Name)
		if !is_name {
			return {}, false, nil
		}
		cname := string(cname_step)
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
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	sel_rows := int(sel_rows_i64)
	per_row_nodes := u64(1) + 2 * u64(kept_cols)
	if u64(sel_rows) > (u64(max(int)) / size_of(tape.Node) - 1) / per_row_nodes {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64 := 1 + u64(sel_rows) * per_row_nodes
	max_nodes := u64(opts.budget.nodes) if opts.budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes {
		return {}, true, tape.Exceeded{at = 0, kind = .Nodes}
	}
	if opts.budget.memory > 0 && total_nodes_u64 * size_of(tape.Node) > opts.budget.memory {
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_nodes := int(total_nodes_u64)

	nodes_raw, nerr := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, true, nerr
	}
	nodes := ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	defer if err != nil {
		free(raw_data(nodes), allocator)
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
		return {}, true, tape.Exceeded{at = 0, kind = .Memory}
	}
	total_answers := ans_per_row if oob_index else sel_rows * ans_per_row
	total_kept := sel_rows if row_partial else 0
	total_missing := sel_rows * missing_cols
	total_mnames := sel_rows * missing_name_bytes

	partial, part_err := tape.partial_block(n_paths, total_answers, total_kept, total_missing, total_mnames, dups, allocator)
	if part_err != nil {
		return {}, true, part_err
	}
	defer if err != nil {
		free(partial, allocator)
	}

	nrows_total := int(info.num_rows)
	ncols_total := len(info.schema.fields)
	counts: []tape.Child_Count
	need_counts := (1 if nrows_total >= int(tape.MAX_CHILDREN) else 0) + (sel_rows if ncols_total >= int(tape.MAX_CHILDREN) else 0)
	if need_counts > 0 {
		craw, cerr := tape.alloc_exact(need_counts * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			return {}, true, cerr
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

	path_counts, pcerr := make([]u32, n_paths, allocator)
	if pcerr != nil {
		return {}, true, pcerr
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
	w := 1
	kept_w := 0
	miss_w := 0
	mname_w := 0

	#no_bounds_check for &bd, bi in bdata {
		b_start := batch_starts[bi]
		r_lo := int(max(plan.row_lo - b_start, 0))
		r_hi := int(min(plan.row_hi - b_start, bd.length))
		for r := r_lo; r < r_hi; r += 1 {
			if max_steps > 0 {
				steps += 1
				if steps > max_steps {
					return {}, true, tape.Exceeded{at = 0, kind = .Steps}
				}
			}
			row_node := tape.Node_Index(w)
			nodes[w] = {n = u32(1 + 2 * kept_cols), kind = .Object, role = .Value, spelling = row_sp}
			w += 1
			if row_partial {
				partial.kept[kept_w] = {node = row_node, index = u32(b_start + i64(r))}
				kept_w += 1
			}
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
				ci := pk.col_idx
				fld := &info.schema.fields[ci]
				klo, kn := field_name_span(fld, name_spans, col_offs[ci].node_lo)
				nodes[w] = {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(fld)}
				w += 1
				val_node := tape.Node_Index(w)
				n, tol, serr := scalar_node_for_cell(backing, fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, r, lax_utf8)
				if serr != nil {
					return {}, true, serr
				}
				tolerated ||= tol
				nodes[w] = n
				w += 1
				for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
					p := demand.ends[pi]
					partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
					path_counts[p] += 1
				}
			}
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
	return doc, true, nil
}

@(private)
arrow_scan_bound :: proc "contextless" (src: []u8, depth: u64) -> u64 {
	_, _ = src, depth
	return u64(tape.NO_NODE) - 1
}

@(private, require_results)
scan_via_read_scan :: proc(
	src: []u8,
	demand: ^tape.Demand,
	$S: Spec,
	read: tape.Read_Options,
	opts: Options,
	allocator: runtime.Allocator,
) -> (tape.Document, tape.Error) {
	walk :: proc "contextless" (
		src: []u8,
		opts: Options,
		h: ^build.Scanner,
		regs: ^hook.Regs,
		a: runtime.Allocator,
		ctx: ^runtime.Context,
	) -> (u64, tape.Error, bool) {
		context = ctx^
		info, perr := parse_metadata(src, S, a, tape.read_depth(opts), opts.budget)
		if perr != nil {
			return 0, perr, false
		}
		defer destroy_file_info(&info)

		lax_utf8 := .Invalid_Utf8 in opts.tolerate
		tolerated := false
		if uerr := check_fields_utf8(info.schema.fields, lax_utf8, &tolerated); uerr != nil {
			return 0, uerr, false
		}

		ncols := len(info.schema.fields)
		keep_cols, kerr := make([]bool, ncols, a)
		if kerr != nil {
			return 0, kerr, false
		}
		defer delete(keep_cols, a)
		_ = analyze_demand(h.demand, &info.schema, info.num_rows, keep_cols)

		col_offs, coerr := compute_col_offsets(&info.schema, a)
		if coerr != nil {
			return 0, coerr, false
		}
		defer delete(col_offs, a)

		lax_utf8_prep := .Invalid_Utf8 in opts.tolerate
		backing, owns_src, bdata, name_spans, berr := prepare_batches(src, &info, col_offs, keep_cols, 0, len(info.batches), opts.budget, a, nil, check_utf8 = !lax_utf8_prep, lax_utf8 = lax_utf8_prep, dups = opts.dups)
		if berr != nil {
			return 0, berr, false
		}
		defer {
			for bd in bdata {
				delete(bd.bufs, a)
			}
			delete(bdata, a)
			delete(name_spans, a)
		}

		if owns_src {
			h.b.doc.src = backing
			h.b.doc.flags += {.Owns_Src}
			h.key_text = backing
		}

		werr: tape.Error
		act: hook.Action
		r := regs^
		root_mode, root_emit, root_scan_end, root_act := scan_open_container(h, &r, {kind = .Array, role = .Value}, .Scan)
		act = root_act
		if root_emit {
			row_loop: for &bd in bdata {
				for row in 0 ..< int(bd.length) {
					row_mode, row_emit, row_scan_end, row_act := scan_open_container(h, &r, {kind = .Object, role = .Value}, root_mode)
					act = row_act
					if act == .Stop || act == .Rest { break row_loop }
					if !row_emit { continue }
					for &fld, ci in info.schema.fields {
						klo, kn := field_name_span(&fld, name_spans, col_offs[ci].node_lo)
						act = scan_emit_token(h, &r, {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&fld)}, row_mode)
						if act == .Stop || act == .Rest { break row_loop }
						if !keep_cols[ci] {
							// Unloaded column: key was emitted so Scanner counts it and closes the row as partial.
							if row_mode == .Scan && act != .Skip {
								act = scan_emit_token(h, &r, {kind = .Null, role = .Value}, .Scan)
								if act == .Stop || act == .Rest { break row_loop }
							}
							continue
						}
						if row_mode == .Scan && act == .Skip { continue }
						werr = feed_scanner_value(h, &r, &act, row_mode, backing, name_spans, &fld, &bd, col_offs[ci].node_lo, col_offs[ci].buf_lo, row, lax_utf8, &tolerated)
						if werr != nil || act == .Stop || act == .Rest { break row_loop }
					}
					act = scan_close_container(h, &r, row_mode, row_scan_end)
					if act == .Stop || act == .Rest { break row_loop }
				}
			}
			if werr == nil && act != .Stop && act != .Rest {
				_ = scan_close_container(h, &r, root_mode, root_scan_end)
			}
		}
		regs^ = r
		return u64(len(backing)), werr, tolerated
	}
	return build.read_scan(src, demand, &FORMATS[S], read, opts, allocator, nil, arrow_scan_bound, walk)
}

@(private = "file")
Scan_Mode :: enum u8 {
	Scan,
	Keep,
	Keep_Stubs,
}

@(private = "file", require_results)
scan_emit_token :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, tok: tape.Token, mode: Scan_Mode) -> hook.Action {
	opens := tok.role == .Value && (tok.kind == .Array || tok.kind == .Object)
	if mode == .Scan {
		if opens && int(regs.c) >= hook.levels_held(h) {
			if !hook.levels_grow(h, int(regs.c) + 1, regs, tok.lo) {
				return .Stop
			}
		}
		r, act := build.scanner_key_skip_hook(h, regs^, tok)
		regs^ = r
		return act
	}
	inner := &h.b
	if opens && int(regs.c) >= hook.levels_held(inner) {
		if !hook.levels_grow(inner, int(regs.c) + 1, regs, tok.lo) {
			return .Stop
		}
	}
	if tok.role <= .Key && tok.kind != .End && uintptr(regs.a) >= hook.rooms_end(inner) {
		if !hook.rooms_grow(inner, regs, tok.lo) {
			return .Stop
		}
	}
	r: hook.Regs
	act: hook.Action
	if mode == .Keep_Stubs {
		r, act = hook.keeps_give(h, regs^, tok, true)
	} else {
		r, act = hook.keeps_give(h, regs^, tok, false)
	}
	regs^ = r
	return act
}

@(private = "file", require_results)
scan_open_container :: proc "contextless" (
	h: ^build.Scanner,
	regs: ^hook.Regs,
	open_tok: tape.Token,
	mode: Scan_Mode,
) -> (child_mode: Scan_Mode, emit_children: bool, send_scan_end: bool, act: hook.Action) {
	if mode != .Scan {
		act = scan_emit_token(h, regs, open_tok, mode)
		if act == .Stop {
			return mode, false, false, .Stop
		}
		return mode, true, false, .Next
	}
	act = scan_emit_token(h, regs, open_tok, .Scan)
	#partial switch act {
	case .Stop, .Rest:
		return .Scan, false, false, act
	case .Skip:
		end_act := scan_emit_token(h, regs, {kind = .End, role = .Value}, .Scan)
		return .Scan, false, false, end_act
	case .Keep, .Keep_Stubs:
		cm := Scan_Mode.Keep_Stubs if act == .Keep_Stubs else Scan_Mode.Keep
		kact := scan_emit_token(h, regs, open_tok, cm)
		if kact == .Stop {
			return cm, false, false, .Stop
		}
		return cm, true, true, .Next
	}
	return .Scan, true, false, .Next
}

@(private = "file", require_results)
scan_close_container :: proc "contextless" (
	h: ^build.Scanner,
	regs: ^hook.Regs,
	child_mode: Scan_Mode,
	send_scan_end: bool,
) -> hook.Action {
	end_tok := tape.Token{kind = .End, role = .Value}
	if child_mode == .Scan {
		return scan_emit_token(h, regs, end_tok, .Scan)
	}
	kact := scan_emit_token(h, regs, end_tok, child_mode)
	if kact == .Stop {
		return .Stop
	}
	if send_scan_end {
		return scan_emit_token(h, regs, end_tok, .Scan)
	}
	return .Next
}

@(private, require_results)
feed_scanner_value :: proc(
	h: ^build.Scanner,
	regs: ^hook.Regs,
	act: ^hook.Action,
	mode: Scan_Mode,
	backing: []u8,
	name_spans: []Buf_Span,
	fld: ^Field,
	bd: ^Batch_Data,
	node_lo, buf_lo: int,
	row: int,
	lax_utf8: bool,
	tolerated: ^bool,
) -> tape.Error {
	#partial switch fld.kind {
	case .List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei := int(lo); ei < int(hi); ei += 1 {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Large_List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 16 || u64(row) > (ospan.n - 16) / 8 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + u64(row) * 8:])))
		hi := i64(intrinsics.unaligned_load((^i64le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 8:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || hi > bd.nodes[node_lo + 1].length || hi > i64(max(int)) {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei := int(lo); ei < int(hi); ei += 1 {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Fixed_Size_List:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		lsz := i64(fld.bit_width)
		if lsz < 0 || len(fld.children) != 1 || (lsz > 0 && (i64(row) >= max(i64) / lsz || (i64(row) + 1) * lsz > bd.nodes[node_lo + 1].length || (i64(row) + 1) * lsz > i64(max(int)))) {
			return fault_at(0, .Bad_Batch)
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		base := int(i64(row) * lsz)
		end_i := int((i64(row) + 1) * lsz)
		for ei in base ..< end_i {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, &fld.children[0], bd, node_lo + 1, buf_lo + 1, ei, lax_utf8, tolerated) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Map:
		if row < 0 { return fault_at(0, .Bad_Batch) }
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		ospan := bd.bufs[buf_lo + 1]
		if ospan.n < 8 || u64(row) > (ospan.n - 8) / 4 {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		lo := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + u64(row) * 4:])))
		hi := i32(intrinsics.unaligned_load((^i32le)(raw_data(backing)[ospan.lo + (u64(row) + 1) * 4:])))
		if lo < 0 || hi < lo || len(fld.children) != 1 || i64(hi) > bd.nodes[node_lo + 1].length {
			return fault_at(ospan.lo, .Bad_Offsets)
		}
		entries := &fld.children[0]
		if entries.kind == .Struct && len(entries.children) == 2 &&
		   (entries.children[0].kind == .Utf8 || entries.children[0].kind == .Large_Utf8) {
			key_fld := &entries.children[0]
			val_fld := &entries.children[1]
			k_ni := node_lo + 2
			k_bi := buf_lo + 3
			kn, kb := field_layout_counts(key_fld)
			v_ni := k_ni + kn
			v_bi := k_bi + kb
			cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Object, role = .Value}, mode)
			act^ = oact
			if !emit { return nil }
			for ei := int(lo); ei < int(hi); ei += 1 {
				kn_node, ktol, kerr := scalar_node_for_cell(backing, key_fld, bd, k_ni, k_bi, ei, lax_utf8)
				if kerr != nil { return kerr }
				tolerated^ ||= ktol
				kn_node.role = .Key
				kn_node.kind = .String
				act^ = scan_emit_token(h, regs, kn_node, cm)
				if act^ == .Stop || act^ == .Rest { return nil }
				if cm != .Scan || act^ != .Skip {
					feed_scanner_value(h, regs, act, cm, backing, name_spans, val_fld, bd, v_ni, v_bi, ei, lax_utf8, tolerated) or_return
					if act^ == .Stop || act^ == .Rest { return nil }
				}
			}
			act^ = scan_close_container(h, regs, cm, send_end)
			return nil
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Array, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		for ei := int(lo); ei < int(hi); ei += 1 {
			feed_scanner_value(h, regs, act, cm, backing, name_spans, entries, bd, node_lo + 1, buf_lo + 2, ei, lax_utf8, tolerated) or_return
			if act^ == .Stop || act^ == .Rest { return nil }
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case .Struct:
		if !bit_is_valid(backing, bd.bufs[buf_lo], row) {
			act^ = scan_emit_token(h, regs, {kind = .Null, role = .Value}, mode)
			return nil
		}
		cm, emit, send_end, oact := scan_open_container(h, regs, {kind = .Object, role = .Value}, mode)
		act^ = oact
		if !emit { return nil }
		c_ni := node_lo + 1
		c_bi := buf_lo + 1
		for &cf in fld.children {
			klo, kn := field_name_span(&cf, name_spans, c_ni)
			act^ = scan_emit_token(h, regs, {lo = klo, n = kn, kind = .String, role = .Key, spelling = field_key_spelling(&cf)}, cm)
			if act^ == .Stop || act^ == .Rest { return nil }
			if cm != .Scan || act^ != .Skip {
				feed_scanner_value(h, regs, act, cm, backing, name_spans, &cf, bd, c_ni, c_bi, row, lax_utf8, tolerated) or_return
				if act^ == .Stop || act^ == .Rest { return nil }
			}
			cn, cb := field_layout_counts(&cf)
			c_ni += cn
			c_bi += cb
		}
		act^ = scan_close_container(h, regs, cm, send_end)
		return nil
	case:
		n, tol, serr := scalar_node_for_cell(backing, fld, bd, node_lo, buf_lo, row, lax_utf8)
		if serr != nil { return serr }
		tolerated^ ||= tol
		act^ = scan_emit_token(h, regs, n, mode)
		return nil
	}
}
