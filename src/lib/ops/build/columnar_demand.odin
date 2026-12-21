package build

import "base:runtime"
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
) -> (plan: Columnar_Demand_Plan) {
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
					for ci in 0 ..< len(keep_cols) {
						if col_match(cols, ci, s) {
							keep_cols[ci] = true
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
		max_names := int(MAX_U32_INT)
		add_bytes := 0
		for m in missing_names {
			if len(m) > max_names - add_bytes {
				return .Out_Of_Memory
			}
			add_bytes += len(m)
		}
		if len(old.names) > max_names - add_bytes || len(missing_names) > max(int) - len(old.missing) {
			return .Out_Of_Memory
		}
		p, perr := tape.partial_block(
			max(len(old.starts) - 1, 0),
			len(old.answers),
			len(old.kept),
			len(missing_names) + len(old.missing),
			add_bytes + len(old.names),
			old.dups,
			balloc,
		)
		if perr != nil { return perr }
		p.facts = old.facts
		copy(p.starts, old.starts)
		copy(p.answers, old.answers)
		copy(p.kept, old.kept)
		nw := 0
		for m, i in missing_names {
			copy(p.names[nw:], m)
			p.missing[i] = {node = tape.ROOT, lo = u32(nw), n = u32(len(m))}
			nw += len(m)
		}
		if len(old.missing) > 0 {
			copy(p.names[nw:], old.names)
			for om, i in old.missing {
				p.missing[len(missing_names) + i] = {node = om.node, lo = om.lo + u32(nw), n = om.n}
			}
		}
		qdoc.partial = p
	}
	return nil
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
	for k in keep_cols {
		if !k {
			return false, nil
		}
	}
	clear(missing_names)
	return true, nil
}
