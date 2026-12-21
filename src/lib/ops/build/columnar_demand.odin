package build

import "base:runtime"
import "stury:lib/base/zstd"
import "stury:lib/core/tape"

// Shared top-level row-range and column-projection analysis for columnar formats (Arrow & Parquet).

Columnar_Demand_Plan :: struct {
	row_lo: i64,
	row_hi: i64,
}

// Analyzes `demand` against `total_rows` and marks demanded columns in `keep_cols` via `col_match`.
// When `col_lax` is given and not all columns are already kept, columns where `col_lax(cols, i)` is true are also kept.
@(require_results)
analyze_columnar_demand :: proc(
	demand: ^tape.Demand,
	total_rows: i64,
	keep_cols: []bool,
	cols: $C,
	$col_match: proc "contextless" (cols: C, col_idx: int, name: string) -> bool,
	col_lax: proc "contextless" (cols: C, col_idx: int) -> bool = nil,
	missing_names: ^[dynamic]string = nil,
	missing_err: ^runtime.Allocator_Error = nil,
) -> (plan: Columnar_Demand_Plan) {
	if missing_names != nil { clear(missing_names) }
	if missing_err != nil { missing_err^ = nil }
	rows := max(total_rows, 0)
	if demand == nil || len(demand.nodes) == 0 || demand.deep || demand.nodes[0].n_ends > 0 || demand.nodes[0].descend != 0 || demand.nodes[0].n_edges == 0 {
		plan.row_lo, plan.row_hi = 0, rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	root := &demand.nodes[0]
	all_cols, all_rows: bool
	plan.row_lo = rows
	plan.row_hi = 0

	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		switch s in e.step {
		case tape.All:
			if s.limit > 0 {
				plan.row_lo = min(plan.row_lo, 0)
				plan.row_hi = max(plan.row_hi, min(i64(s.limit), rows))
			} else {
				all_rows = true
			}
		case tape.Index:
			if idx, ok := tape.index_in(i64(s), u64(rows)); ok {
				plan.row_lo = min(plan.row_lo, i64(idx))
				plan.row_hi = max(plan.row_hi, i64(idx) + 1)
			}
		case tape.Slice:
			lo, hi := slice_bounds(s, rows)
			if lo < hi {
				plan.row_lo = min(plan.row_lo, lo)
				plan.row_hi = max(plan.row_hi, hi)
			}
		case tape.Name, tape.Descend:
			all_rows, all_cols = true, true
		}

		if all_cols {
			continue
		}
		rn := &demand.nodes[e.to]
		if rn.n_ends > 0 || rn.descend != 0 {
			all_cols = true
		} else {
			for cei in rn.edges ..< rn.edges + rn.n_edges {
				ce := demand.edges[cei]
				if name, is_name := ce.step.(tape.Name); is_name {
					s := string(name)
					matched := false
					for ci in 0 ..< len(keep_cols) {
						if col_match(cols, ci, s) {
							keep_cols[ci] = true
							matched = true
						}
					}
					if !matched && missing_names != nil {
						dup := false
						for existing in missing_names^ {
							if existing == s { dup = true; break }
						}
						if !dup {
							if _, aerr := append(missing_names, s); aerr != nil && missing_err != nil && missing_err^ == nil {
								missing_err^ = aerr
							}
						}
					}
				} else {
					all_cols = true
				}
			}
		}
	}

	if all_cols {
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		if missing_names != nil { clear(missing_names) }
	} else if col_lax != nil {
		for i in 0 ..< len(keep_cols) {
			if col_lax(cols, i) { keep_cols[i] = true }
		}
	}
	if all_rows {
		plan.row_lo, plan.row_hi = 0, rows
	} else if plan.row_lo > plan.row_hi {
		plan.row_lo, plan.row_hi = 0, 0
	}
	return plan
}

// Validates row count, per-row node stride, `int` byte size, and `budget.nodes`/`NO_NODE` limits for a flat table.
@(require_results)
check_flat_nodes :: proc(num_rows: i64, per_row_nodes: u64, budget: tape.Budget) -> (nrows: int, total_nodes: u64, err: tape.Error) {
	if num_rows < 0 || num_rows > i64(max(int)) || per_row_nodes == 0 || u64(num_rows) > (u64(max(int)) / size_of(tape.Node) - 1) / per_row_nodes {
		return 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes = 1 + u64(num_rows) * per_row_nodes
	max_nodes := min(u64(budget.nodes), u64(tape.NO_NODE) - 1) if budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes > max_nodes {
		return 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
	return int(num_rows), total_nodes, nil
}

// Validates flat-table node/memory budgets, allocates the node array, and initializes the root `.Array` node.
// Shared by Arrow and Parquet flat `build` / `build_flat_parallel` paths.
@(require_results)
alloc_flat_table_nodes :: proc(
	num_rows: i64,
	ncols: int,
	budget: tape.Budget,
	mem_limit: u64,
	allocator: runtime.Allocator,
) -> (nodes: []tape.Node, nrows, need_counts: int, err: tape.Error) {
	if ncols < 0 || u64(ncols) >= u64(tape.NO_NODE) - 1 {
		return nil, 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
	total_nodes_u64: u64
	nrows, total_nodes_u64 = check_flat_nodes(num_rows, 1 + u64(ncols), budget) or_return
	total_nodes := int(total_nodes_u64)
	need_counts = (1 if nrows >= int(tape.MAX_CHILDREN) else 0) + (nrows if ncols >= int(tape.MAX_CHILDREN) else 0)
	if total_nodes_u64 * size_of(tape.Node) + u64(need_counts) * size_of(tape.Child_Count) > mem_limit {
		return nil, 0, 0, tape.Exceeded{at = 0, kind = .Memory}
	}
	nodes_raw := tape.alloc_exact(total_nodes * size_of(tape.Node), align_of(tape.Node), allocator) or_return
	nodes = ([^]tape.Node)(raw_data(nodes_raw))[:total_nodes]
	nodes[0] = {n = u32(total_nodes), kind = .Array, role = .Value, spelling = u16(min(nrows, int(tape.MAX_CHILDREN)))}
	return nodes, nrows, need_counts, nil
}

// Marks a pruned columnar row document (`qdoc`) as partial with full root column count `ncols_total`
// and appends any pruned-away `missing_names` to `qdoc.partial` (allocating from arena `balloc`).
// Requires `qdoc.partial != nil` (produced by `build.query`) and an arena `balloc` (does not free replaced `counts`/`partial`).
@(require_results)
finalize_pruned_row :: proc(
	qdoc: ^tape.Document,
	ncols_total: int,
	missing_names: []string,
	balloc: runtime.Allocator,
) -> tape.Error {
	if len(qdoc.nodes) == 0 {
		return nil
	}
	qdoc.nodes[0].spelling = (qdoc.nodes[0].spelling & tape.CONTAINER_STYLE) | tape.CONTAINER_PARTIAL | u16(min(ncols_total, int(tape.MAX_CHILDREN)))
	if ncols_total >= int(tape.MAX_CHILDREN) {
		if len(qdoc.counts) > 0 && qdoc.counts[0].node == tape.ROOT {
			qdoc.counts[0].count = u32(ncols_total)
		} else {
			need_n := len(qdoc.counts) + 1
			new_counts, cerr := tape.alloc_slice(tape.Child_Count, need_n, balloc, zero = false)
			if cerr != nil { return cerr }
			new_counts[0] = {node = tape.ROOT, count = u32(ncols_total)}
			copy(new_counts[1:], qdoc.counts)
			qdoc.counts = new_counts
		}
	}
	if len(missing_names) > 0 {
		old := qdoc.partial
		if old == nil {
			return tape.Bad_Option{"doc"}
		}
		p, nw, perr := tape.partial_extend(old, missing_names, len(missing_names), old.dups, balloc)
		if perr != nil { return perr }
		off := u32(0)
		for m, i in missing_names {
			p.missing[i] = {node = tape.ROOT, lo = off, n = u32(len(m))}
			off += u32(len(m))
		}
		for om, i in old.missing {
			p.missing[len(missing_names) + i] = {node = om.node, lo = om.lo + nw, n = om.n}
		}
		qdoc.partial = p
	}
	return nil
}

// Reports whether every element of `s` is true.
@(require_results)
all_bools_true :: #force_inline proc "contextless" (s: []bool) -> bool {
	for b in s {
		if !b { return false }
	}
	return true
}

// Reports whether already-decoded columnar batch columns (`loaded`, nil meaning all columns) cover `want`.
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

// Clones a column-selection mask and extracts its ascending kept indices when `!all_cols && len(keep_cols) > 0`.
@(require_results)
save_keep_cols :: proc(
	keep_cols: []bool,
	all_cols: bool,
	ncols_total: int,
	allocator: runtime.Allocator,
) -> (saved_keep: []bool, kept_indices: []int, kept_n: int, err: runtime.Allocator_Error) {
	kept_n = ncols_total
	if all_cols || len(keep_cols) == 0 {
		return nil, nil, kept_n, nil
	}
	sk := tape.alloc_slice(bool, len(keep_cols), allocator, zero = false) or_return
	copy(sk, keep_cols)
	kept_n = 0
	for k in sk {
		if k { kept_n += 1 }
	}
	if kept_n == 0 {
		return sk, nil, 0, nil
	}
	ki, kerr := tape.alloc_slice(int, kept_n, allocator, zero = false)
	if kerr != nil {
		delete(sk, allocator)
		return nil, nil, 0, kerr
	}
	w := 0
	for k, ci in sk {
		if k {
			ki[w] = ci
			w += 1
		}
	}
	return sk, ki, kept_n, nil
}

// Projects top-level row `demand` onto a columnar schema of `len(keep_cols)` columns (caller must pass zeroed `keep_cols`).
// Marks columns with invalid UTF-8 names (via `col_invalid_utf8`) and matching `tape.Name` steps (via `col_equals`)
// in `keep_cols`, collects unmatched demanded names in `missing_names`, and returns `all_cols = true` when every
// column must be kept (or when demand uses a non-Name step / deep descent).
@(require_results)
analyze_row_demand :: proc(
	demand: ^tape.Demand,
	ctx: $C,
	keep_cols: []bool,
	missing_names: ^[dynamic]string,
	$col_invalid_utf8: proc "contextless" (ctx: C, ci: int) -> bool,
	$col_equals: proc "contextless" (ctx: C, ci: int, name: string) -> bool,
) -> (all_cols: bool, err: tape.Error) {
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
	for ci in 0 ..< ncols {
		if col_invalid_utf8(ctx, ci) {
			keep_cols[ci] = true
		}
	}
	if root.n_edges == 0 {
		if !all_bools_true(keep_cols) {
			return false, nil
		}
		return true, nil
	}
	for ei in root.edges ..< root.edges + root.n_edges {
		e := demand.edges[ei]
		if name, is_name := e.step.(tape.Name); is_name {
			sname := string(name)
			matched := false
			for ci in 0 ..< ncols {
				if col_equals(ctx, ci, sname) {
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
	if !all_bools_true(keep_cols) {
		return false, nil
	}
	clear(missing_names)
	return true, nil
}

// Decompresses one Zstd frame of exact size `uncomp_size` into `out`, mapping decoder errors to `tape.Error`.
@(require_results)
zstd_decompress_exact :: proc(
	zdec: ^zstd.Decoder,
	src: []u8,
	uncomp_size: int,
	out: ^[dynamic]u8,
	max_decomp: u64,
	at: u64,
	rules: ^tape.Rules,
	bad_compression_detail: u8,
	allocator: runtime.Allocator,
) -> (data: []u8, err: tape.Error) {
	zopts := zstd.Options{max_window_size = min(max_decomp, zstd.DEFAULT_MAX_WINDOW_SIZE)}
	if zerr := zstd.decompress_exact_with(zdec, src, uncomp_size, out, allocator, zopts); zerr != .None {
		if zerr == .Output_Limit_Exceeded || zerr == .Window_Too_Large {
			return nil, tape.Exceeded{at = at, kind = .Memory}
		}
		if zerr == .Out_Of_Memory {
			return nil, runtime.Allocator_Error.Out_Of_Memory
		}
		return nil, tape.Fault{at = at, rules = rules, kind = .Bad_Char, detail = bad_compression_detail}
	}
	return out[:], nil
}

// Reports whether `demand` is a single-level flat-table projection eligible for fast columnar materialization.
@(require_results)
is_flat_table_demand :: proc "contextless" (demand: ^tape.Demand, dups: tape.Duplicates, ncols: int, check_ncols: bool) -> bool {
	if demand == nil || demand.deep || demand.limited || demand.facts || dups == .Group || dups == .All || (check_ncols && ncols >= int(tape.MAX_CHILDREN)) {
		return false
	}
	if len(demand.nodes) == 0 {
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
	return tape.demand_is_flat_row_fields(demand, re.to)
}

Flat_Pick :: struct {
	name:     string,
	col_idx:  int,
	path_lo:  u32,
	path_n:   u32,
	mname_lo: u32,
}

Flat_Pick_Summary :: struct {
	kept_cols:          int,
	missing_cols:       int,
	missing_name_bytes: int,
	ans_per_row:        int,
	has_dates:          bool,
	row_sp:             u16,
}

@(require_results)
flat_row_partial :: #force_inline proc "contextless" (step: tape.Step, num_rows: i64) -> (row_partial, is_index_step: bool) {
	#partial switch s in step {
	case tape.All:
		return s.limit > 0 && i64(s.limit) < num_rows, false
	case tape.Index:
		return true, true
	case tape.Slice:
		return true, false
	}
	return false, false
}

init_partial_starts :: #force_inline proc "contextless" (
	demand: ^tape.Demand,
	picks: []Flat_Pick,
	ans_rows: u32,
	partial: ^tape.Partial,
	path_counts: []u32,
) {
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			path_counts[demand.ends[pi]] += ans_rows
		}
	}
	acc := u32(0)
	for p in 0 ..< len(path_counts) {
		partial.starts[p] = acc
		acc += path_counts[p]
		path_counts[p] = partial.starts[p]
	}
	partial.starts[len(path_counts)] = acc
}

fill_oob_missing :: proc "contextless" (
	demand: ^tape.Demand,
	picks: []Flat_Pick,
	partial: ^tape.Partial,
	path_counts: []u32,
) {
	for pk in picks {
		for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
			p := demand.ends[pi]
			partial.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
			path_counts[p] += 1
		}
	}
}

// Populates `partial.names`, `partial.missing`, and `partial.answers` for a single-row flat template.
// When `kept_order` is nil, found answers are emitted in `picks` order; otherwise in `kept_order` (schema order).
fill_flat_row_partial :: #force_inline proc "contextless" (
	demand: ^tape.Demand,
	picks: []Flat_Pick,
	kept_order: []int,
	partial: ^tape.Partial,
	path_counts: []u32,
) {
	mw := 0
	ki := 0
	for pk in picks {
		if pk.col_idx < 0 {
			copy(partial.names[pk.mname_lo:], pk.name)
			partial.missing[mw] = {node = tape.ROOT, lo = pk.mname_lo, n = u32(len(pk.name))}
			mw += 1
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = tape.ROOT, outcome = .Missing}
				path_counts[p] += 1
			}
			continue
		}
		if kept_order == nil {
			val_node := tape.Node_Index(2 + 2 * ki)
			for pi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[pi]
				partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
				path_counts[p] += 1
			}
			ki += 1
		}
	}
	if kept_order != nil {
		for pi, slot in kept_order {
			pk := picks[pi]
			val_node := tape.Node_Index(2 + 2 * slot)
			for epi in pk.path_lo ..< pk.path_lo + pk.path_n {
				p := demand.ends[epi]
				partial.answers[path_counts[p]] = {node = val_node, outcome = .Found}
				path_counts[p] += 1
			}
		}
	}
}

// Copies dynamic node/count arrays into exact allocations and finalizes a `tape.Document`.
// Clears `owns_src^` if `builder_dups` destroys `doc` on error (including `backing` when `.Owns_Src`).
@(require_results)
finish_dyn_doc :: proc(
	backing: []u8,
	owns_src: ^bool,
	root_close: u64,
	flags: tape.Doc_Flags,
	present: tape.Facts,
	f: ^tape.Format,
	nodes_dyn: []tape.Node,
	counts_dyn: []tape.Child_Count,
	dups: tape.Duplicates,
	seed: u64,
	allocator: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	doc_built := false
	nodes_raw, nerr := tape.alloc_exact(len(nodes_dyn) * size_of(tape.Node), align_of(tape.Node), allocator)
	if nerr != nil {
		return {}, nerr
	}
	out_nodes := ([^]tape.Node)(raw_data(nodes_raw))[:len(nodes_dyn)]
	copy(out_nodes, nodes_dyn)
	defer if err != nil && !doc_built {
		free(raw_data(out_nodes), allocator)
	}

	out_counts: []tape.Child_Count
	if len(counts_dyn) > 0 {
		craw, cerr := tape.alloc_exact(len(counts_dyn) * size_of(tape.Child_Count), align_of(tape.Child_Count), allocator)
		if cerr != nil {
			return {}, cerr
		}
		out_counts = ([^]tape.Child_Count)(raw_data(craw))[:len(counts_dyn)]
		copy(out_counts, counts_dyn)
	}
	defer if err != nil && !doc_built && raw_data(out_counts) != nil {
		free(raw_data(out_counts), allocator)
	}

	doc = {
		src        = backing,
		nodes      = out_nodes,
		format     = f,
		flags      = flags,
		present    = present,
		counts     = out_counts,
		root_close = root_close,
		allocator  = allocator,
	}
	doc_built = true
	if derr := builder_dups(&doc, dups, nil, seed); derr != nil {
		if owns_src != nil { owns_src^ = false }
		return {}, derr
	}
	return doc, nil
}
