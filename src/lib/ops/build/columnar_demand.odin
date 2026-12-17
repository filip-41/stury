package build

import "base:runtime"
import "stury:lib/core/tape"

// Shared top-level row-range and column-projection analysis for columnar formats (Arrow & Parquet).

Columnar_Demand_Plan :: struct {
	all_cols: bool,
	all_rows: bool,
	row_lo:   i64,
	row_hi:   i64,
}

// Analyzes `demand` against `total_rows` and marks demanded columns in `keep_cols` via `col_match`.
// Callers with lax invalid-UTF8 column names may mark those columns kept in `keep_cols` afterwards.
@(require_results)
analyze_columnar_demand :: proc(
	demand: ^tape.Demand,
	total_rows: i64,
	keep_cols: []bool,
	cols: $C,
	$col_match: proc "contextless" (cols: C, col_idx: int, name: string) -> bool,
) -> (plan: Columnar_Demand_Plan) {
	if demand == nil || len(demand.nodes) == 0 || demand.deep {
		plan.all_cols, plan.all_rows = true, true
		plan.row_lo, plan.row_hi = 0, total_rows
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
		return
	}
	root := &demand.nodes[0]
	if root.n_ends > 0 || root.descend != 0 || root.n_edges == 0 {
		plan.all_cols, plan.all_rows = true, true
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
			if idx, ok := tape.index_in(i64(s), u64(total_rows)); ok {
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
			plan.all_rows, plan.all_cols = true, true
		}

		rn := &demand.nodes[e.to]
		if rn.n_ends > 0 || rn.descend != 0 {
			plan.all_cols = true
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
					plan.all_cols = true
				}
			}
		}
	}

	if plan.all_cols {
		for i in 0 ..< len(keep_cols) { keep_cols[i] = true }
	}
	if plan.all_rows {
		plan.row_lo, plan.row_hi = 0, total_rows
	} else if plan.row_lo > plan.row_hi {
		plan.row_lo, plan.row_hi = 0, 0
	}
	return plan
}

// Resolves the top-level row selector step (`path[0]`) for columnar `find` (Arrow and Parquet).
// Returns `resolved = true` with `row_idx` in `[0, num_rows)` when a row is selected, or `resolved = false`
// with an immediate `early` answer or `err`.
@(require_results)
resolve_columnar_row_step :: proc "contextless" (
	step: tape.Step,
	num_rows: i64,
	allow_slice := true,
) -> (row_idx: i64, early: tape.Span_Answer, err: tape.Error, resolved: bool) {
	#partial switch s0 in step {
	case tape.Index:
		idx, ok := tape.index_in(i64(s0), u64(num_rows))
		if !ok { return 0, {outcome = .Missing}, nil, false }
		return i64(idx), {}, nil, true
	case tape.All:
		if num_rows == 0 { return 0, {outcome = .Missing}, nil, false }
		return 0, {}, nil, true
	case tape.Slice:
		if !allow_slice { return 0, {}, tape.Bad_Option{"path"}, false }
		lo := i64(s0.lo)
		if lo < 0 { lo = max(num_rows + lo, 0) }
		hi := num_rows
		if h, ok := s0.hi.?; ok {
			hi = i64(h)
			if hi < 0 { hi = max(num_rows + hi, 0) }
		}
		if lo >= min(hi, num_rows) { return 0, {outcome = .Missing}, nil, false }
		return lo, {}, nil, true
	case tape.Name:
		return 0, {kind = .Array, outcome = .Wrong_Kind}, nil, false
	case:
		return 0, {}, tape.Bad_Option{"path"}, false
	}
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
	if num_rows < 0 || num_rows > i64(max(int)) || num_rows > max(i64) / i64(1 + ncols) - 1 {
		return nil, 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
	nrows = int(num_rows)
	total_nodes_u64 := 1 + u64(nrows) * u64(1 + ncols)
	max_nodes := u64(budget.nodes) if budget.nodes != 0 else u64(tape.NO_NODE) - 1
	if total_nodes_u64 > max_nodes || total_nodes_u64 > u64(max(int)) / size_of(tape.Node) {
		return nil, 0, 0, tape.Exceeded{at = 0, kind = .Nodes}
	}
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
