package sql

import "base:runtime"
import "stury:lib/core/tape"
import "stury:lib/query"

// Frozen, immutable, read-only join-index cache built once over shared `--with` aux sources
// and probed concurrently by worker threads via `query.hash_index_lookup_indices` with zero locks.
@(private)
Shared_Join_Slot :: struct {
	ready: bool,
	index: query.Hash_Index,
}

Shared_Join_Cache :: struct {
	h:         query.Heap,
	slots:     []Shared_Join_Slot,
	allocator: runtime.Allocator,
}

// Callback that materializes `Aux_Table` values directly onto `h` so every value touched
// during `shared_join_cache_build` belongs to `c.h` (zero cross-heap refcounting).
Aux_Load_Proc :: #type proc(ctx: rawptr, h: ^query.Heap, allocator: runtime.Allocator) -> (aux: []Aux_Table, ok: bool)

@(private = "file")
expr_uses_param_or_embed :: proc(e: ^Expr, max_depth: int) -> bool {
	pred :: proc(node: ^Expr, _: rawptr) -> (hit, stop_children: bool) {
		#partial switch node.kind {
		case .Param, .Embed, .Array_Embed, .Exists_Embed:
			return true, true
		}
		return false, false
	}
	return expr_any(e, pred, nil, max_depth, on_depth = true)
}

@(private = "file")
join_is_shareable :: proc(j: Join_Clause) -> bool {
	if j.table.source != .Aux || len(j.equi_keys) == 0 || j.kind == .Cross || j.kind == .Right || j.kind == .Full {
		return false
	}
	for ek in j.equi_keys {
		if ek.right_expr == nil || expr_uses_param_or_embed(ek.right_expr, DEFAULT_MAX_DEPTH) {
			return false
		}
	}
	return true
}

// Builds a frozen shared `Shared_Join_Cache` for all static `.Aux` equi-joins in `prog`.
// Returns `(nil, .Done)` when `prog` has no shareable aux equi-joins.
shared_join_cache_build :: proc(
	prog: ^Program,
	load_aux: Aux_Load_Proc,
	load_ctx: rawptr,
	budget := tape.Budget{},
	allocator := context.allocator,
) -> (cache: ^Shared_Join_Cache, end: query.Run_End) {
	if prog == nil || prog.stmt == nil || load_aux == nil || len(prog.stmt.joins) == 0 {
		return nil, .Done
	}
	if prog.exec_mode != .Row_Stream_With_Aux && !is_parallel_algebraic_group(prog) && !is_parallel_stream_limit(prog) {
		return nil, .Done
	}
	s := prog.stmt
	has_any := false
	for j in s.joins {
		if join_is_shareable(j) {
			has_any = true
			break
		}
	}
	if !has_any {
		return nil, .Done
	}
	c, aerr := new(Shared_Join_Cache, allocator)
	if aerr != nil || c == nil {
		return nil, .Exceeded
	}
	c.allocator = allocator
	query.heap_init(&c.h, allocator, budget.memory, depth = int(budget.depth))
	ok := false
	defer if !ok {
		shared_join_cache_destroy(c)
	}
	slots, serr := make([]Shared_Join_Slot, len(s.joins), allocator)
	if serr != nil {
		return nil, .Exceeded
	}
	c.slots = slots

	h_alloc := query.heap_allocator(&c.h)
	aux, loaded := load_aux(load_ctx, &c.h, h_alloc)
	defer {
		for a in aux {
			query.release(&c.h, a.value)
		}
		delete(aux, h_alloc)
	}
	if !loaded {
		return nil, map_heap_end(&c.h)
	}

	tmp_run := Run{prog = prog, h = &c.h, aux = aux}
	eval_ctx_init(&tmp_run.ec, prog, &c.h, {budget = budget}, aux)
	defer eval_ctx_destroy_err(&tmp_run.ec)

	tmp_tuple, terr := make([]query.Value, s.table_count, h_alloc)
	if terr != nil {
		return nil, .Exceeded
	}
	defer delete(tmp_tuple, h_alloc)

	for j, ji in s.joins {
		if !join_is_shareable(j) {
			continue
		}
		right_idx := ji + 1
		rows := make([dynamic]query.Value, 0, 32, h_alloc)
		cend := collect_table_rows(&tmp_run, j.table, nil, &rows)
		if cend != .Done {
			for r in rows { query.release(&c.h, r) }
			delete(rows)
			return nil, cend
		}
		c.slots[ji].ready = true
		had_temporal := false
		iend := build_equi_index(&tmp_run, &c.slots[ji].index, rows[:], tmp_tuple, right_idx, j.equi_keys, use_right = true, freeze = true, had_temporal_out = &had_temporal)
		for r in rows { query.release(&c.h, r) }
		delete(rows)
		if iend != .Done {
			return nil, iend
		}
		if had_temporal {
			query.hash_index_destroy(&c.slots[ji].index)
			c.slots[ji].ready = false
		}
	}
	ok = true
	return c, .Done
}

shared_join_cache_destroy :: proc(cache: ^Shared_Join_Cache) {
	if cache == nil {
		return
	}
	alloc := cache.allocator
	for &sl in cache.slots {
		if sl.ready {
			query.hash_index_destroy(&sl.index)
		}
	}
	delete(cache.slots, alloc)
	query.heap_destroy(&cache.h)
	free(cache, alloc)
}
