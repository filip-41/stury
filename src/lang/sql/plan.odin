package sql

import "base:runtime"
import "core:mem"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Plan` demand extraction (main, aux, and URIs) and plan assembly.

@(private)
MAX_PLAN_RAW_PATHS :: query.MAX_DEMAND_PATHS * 4

@(private)
Source_Collector :: struct {
	name:         string,
	is_uri:       bool,
	whole:        bool,
	facts:        bool,
	reason:       query.Whole_Reason,
	paths:        [dynamic]query.Demand_Path,
	ref_count:    int,
	bounded_refs: int,
	has_bound:    bool,
	max_records:  u64,
}

@(private)
Demand_Set :: struct {
	prog:           ^Program,
	scratch:        runtime.Allocator,
	max_depth:      int,
	main:           Source_Collector, // record-level paths (framed rows)
	main_doc:       Source_Collector, // document-level paths (unframed single docs / arrays)
	aux:            [dynamic]Source_Collector,
	embeds:         [dynamic]query.Embed_Plan_Summary,
	extra_serial:   [dynamic]string,
	from_embed_sp:  query.Per_Element_Split, // inherited split from `FROM ~jq(...)` / `FROM ~jsonpath(...)`
	has_from_split: bool,
	capture_slots:  bool,
	has_param:      bool,
	err:            runtime.Allocator_Error,
}

@(private)
get_aux_collector :: proc(ds: ^Demand_Set, name: string, is_uri := false) -> ^Source_Collector {
	for &a in ds.aux {
		if a.name == name {
			if is_uri { a.is_uri = true }
			return &a
		}
	}
	sc := Source_Collector{name = name, is_uri = is_uri}
	sc.paths.allocator = ds.scratch
	if _, err := append(&ds.aux, sc); err != nil {
		ds.err = err
		return nil
	}
	return &ds.aux[len(ds.aux) - 1]
}

@(private)
add_source_path :: proc(ds: ^Demand_Set, sc: ^Source_Collector, prefix, steps: []tape.Step, grain: tape.Grain, insert_all := false) {
	if ds.err != nil || sc == nil || sc.whole {
		return
	}
	if len(prefix) == 0 && len(steps) == 0 && !insert_all && grain == .Whole {
		sc.whole, sc.reason = true, .Identity
		return
	}
	if len(sc.paths) >= MAX_PLAN_RAW_PATHS {
		sc.whole, sc.reason = true, .Too_Wide
		return
	}
	extra := 1 if insert_all else 0
	combined, err := make([]tape.Step, len(prefix) + extra + len(steps), ds.scratch)
	if err != nil {
		ds.err = err
		return
	}
	copy(combined[:len(prefix)], prefix)
	if insert_all {
		combined[len(prefix)] = tape.All{}
	}
	copy(combined[len(prefix) + extra:], steps)
	if _, aerr := append(&sc.paths, query.Demand_Path{steps = combined, grain = grain}); aerr != nil {
		ds.err = aerr
	}
}

@(private)
merge_source_demand_into :: proc(ds: ^Demand_Set, sc: ^Source_Collector, prefix: []tape.Step, sd: ^query.Source_Demand, insert_all := false) {
	if ds.err != nil || sc == nil || sd == nil {
		return
	}
	n := query.need_prefix(ds.scratch, prefix, query.need_from_source_demand(ds.scratch, sd^), max_depth = 0)
	if n.facts {
		sc.facts = true
	}
	if n.whole {
		sc.whole = true
		if sc.reason == .None {
			sc.reason = n.reason if n.reason != .None else .Whole_Op
		}
		return
	}
	for p in n.paths {
		add_source_path(ds, sc, nil, p.steps, p.grain, insert_all = insert_all)
	}
}

@(private)
add_serial_why :: proc(ds: ^Demand_Set, why: string) {
	if why == "" || in_name_list(ds.extra_serial[:], why) {
		return
	}
	if _, err := append(&ds.extra_serial, why); err != nil {
		ds.err = err
	}
}

// Per-table scratch demand collector for statements with joins, UNNEST, LATERAL, or embedded tables.
@(private)
Table_Need_Map :: struct {
	stmt:          ^Select_Stmt,
	outer_map:     ^Table_Need_Map,
	slots:         []Source_Collector,
	visible_slots: int, // number of leading slots visible to the currently analyzed LATERAL child
}

@(private = "file")
mark_table_whole :: proc(tmap: ^Table_Need_Map, ti: int) {
	if tmap == nil || ti < 0 || ti >= len(tmap.slots) {
		return
	}
	tmap.slots[ti].whole = true
	tmap.slots[ti].reason = .Identity
}

// Resolves `outer_idx` into the exact `(Table_Need_Map, slot_index)` along the nested `LATERAL` chain,
// matching `build_outer_tables`'s `[ancestors..., preceding_local...]` layout.
@(private)
outer_slot_at :: proc(tmap: ^Table_Need_Map, outer_idx: int) -> ^Source_Collector {
	if tmap == nil || tmap.outer_map == nil || outer_idx < 0 {
		return nil
	}
	// Walk up `outer_map` chain to collect maps in outermost-to-innermost order.
	chain: [256]^Table_Need_Map
	n := 0
	cur := tmap.outer_map
	for cur != nil && n < len(chain) {
		chain[n] = cur
		n += 1
		cur = cur.outer_map
	}
	if cur != nil {
		// Depth exceeded static chain capacity; caller falls back.
		return nil
	}
	rem := outer_idx
	for i := n - 1; i >= 0; i -= 1 {
		m := chain[i]
		lim := min(m.visible_slots, len(m.slots))
		if rem < lim {
			return &m.slots[rem]
		}
		rem -= lim
	}
	return nil
}

@(private = "file")
steps_have_ci :: proc "contextless" (step_ci: []bool) -> bool {
	for b in step_ci {
		if b {
			return true
		}
	}
	return false
}

@(private = "file")
mark_slot_whole_ci :: proc(sc: ^Source_Collector) {
	if sc == nil {
		return
	}
	sc.whole = true
	if sc.reason == .None {
		sc.reason = .Whole_Op
	}
}

@(private = "file")
record_slot_access :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, ti: int, is_outer: bool, steps: []tape.Step, grain: tape.Grain, step_ci: []bool = nil) {
	has_ci := steps_have_ci(step_ci)
	permissive_ci := has_ci && ds.prog != nil && ds.prog.permissive
	if is_outer {
		if ti < 0 {
			for cur := tmap.outer_map if tmap != nil else nil; cur != nil; cur = cur.outer_map {
				lim := min(cur.visible_slots, len(cur.slots))
				for k in 0 ..< lim {
					if has_ci {
						mark_slot_whole_ci(&cur.slots[k])
					} else {
						add_source_path(ds, &cur.slots[k], nil, steps, grain)
					}
				}
			}
			return
		}
		if sc := outer_slot_at(tmap, ti); sc != nil {
			if permissive_ci {
				mark_slot_whole_ci(sc)
			} else {
				add_source_path(ds, sc, nil, steps, grain)
			}
		} else {
			ds.main.whole, ds.main.reason = true, .Whole_Op
			ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
		}
		return
	}
	if tmap == nil || len(tmap.slots) == 0 {
		if permissive_ci {
			mark_slot_whole_ci(&ds.main)
			mark_slot_whole_ci(&ds.main_doc)
		} else {
			add_source_path(ds, &ds.main, nil, steps, grain)
			add_source_path(ds, &ds.main_doc, nil, steps, grain, insert_all = true)
		}
		return
	}
	if ti < 0 {
		// Unqualified case-insensitive columns probe every table in scope at runtime (including tables that
		// lack the column). Exact-case partial scans would taint on missing keys and cannot retry aux sources
		// or post-emit streaming records, so request whole rows on candidate slots.
		for k in 0 ..< len(tmap.slots) {
			if has_ci {
				mark_slot_whole_ci(&tmap.slots[k])
			} else {
				add_source_path(ds, &tmap.slots[k], nil, steps, grain)
			}
		}
		// Unqualified paths inside a LATERAL subquery may fall back to visible outer scopes.
		for cur := tmap.outer_map; cur != nil; cur = cur.outer_map {
			lim := min(cur.visible_slots, len(cur.slots))
			for k in 0 ..< lim {
				if has_ci {
					mark_slot_whole_ci(&cur.slots[k])
				} else {
					add_source_path(ds, &cur.slots[k], nil, steps, grain)
				}
			}
		}
		return
	}
	if ti >= len(tmap.slots) {
		return
	}
	if permissive_ci {
		mark_slot_whole_ci(&tmap.slots[ti])
	} else {
		add_source_path(ds, &tmap.slots[ti], nil, steps, grain)
	}
}

@(private)
collect_expr_demands :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, e: ^Expr, grain: tape.Grain, depth := 0) {
	if e == nil || ds.err != nil {
		return
	}
	if depth > ds.max_depth {
		ds.main.whole, ds.main.reason = true, .Whole_Op
		ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
		return
	}
	switch e.kind {
	case .Literal:
	case .Param:
		ds.has_param = true
	case .Path:
		if e.alias_ref >= 0 {
			return
		}
		if e.whole_row {
			if e.is_outer {
				if sc := outer_slot_at(tmap, e.table_idx); sc != nil {
					sc.whole, sc.reason = true, .Identity
				} else {
					ds.main.whole, ds.main.reason = true, .Whole_Op
					ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
				}
			} else if tmap != nil && e.table_idx >= 0 && e.table_idx < len(tmap.slots) {
				tmap.slots[e.table_idx].whole = true
				tmap.slots[e.table_idx].reason = .Identity
			} else if tmap == nil || len(tmap.slots) == 0 {
				ds.main.whole, ds.main.reason = true, .Whole_Op
				ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
			}
			return
		}
		record_slot_access(ds, tmap, e.table_idx, e.is_outer, e.steps, grain, e.step_ci)
	case .Is_Null:
		collect_expr_demands(ds, tmap, e.a, .Exists, depth + 1)
	case .Is_Bool, .Unary, .Cast:
		collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
	case .Binary, .Like:
		collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
		collect_expr_demands(ds, tmap, e.b, .Whole, depth + 1)
	case .Between:
		collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
		collect_expr_demands(ds, tmap, e.b, .Whole, depth + 1)
		collect_expr_demands(ds, tmap, e.c, .Whole, depth + 1)
	case .In_List:
		collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
		for item in e.list {
			collect_expr_demands(ds, tmap, item, .Whole, depth + 1)
		}
	case .Case:
		collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
		for w in e.whens {
			collect_expr_demands(ds, tmap, w.cond, .Whole, depth + 1)
			collect_expr_demands(ds, tmap, w.then, .Whole, depth + 1)
		}
		collect_expr_demands(ds, tmap, e.b, .Whole, depth + 1)
	case .Call:
		for arg in e.list {
			collect_expr_demands(ds, tmap, arg, .Whole, depth + 1)
		}
		if e.filter != nil {
			collect_expr_demands(ds, tmap, e.filter, .Whole, depth + 1)
		}
		if e.over != nil {
			for pe in e.over.partition_by {
				collect_expr_demands(ds, tmap, pe, .Whole, depth + 1)
			}
			for oi in e.over.order_by {
				collect_expr_demands(ds, tmap, oi.expr, .Whole, depth + 1)
			}
			collect_expr_demands(ds, tmap, e.over.frame_start.expr, .Whole, depth + 1)
			collect_expr_demands(ds, tmap, e.over.frame_end.expr, .Whole, depth + 1)
		}
	case .Embed, .Array_Embed, .Exists_Embed:
		collect_scalar_embed_demand(ds, tmap, e, grain, depth + 1)
	case .Subquery, .In_Subquery, .Exists_Subquery:
		if e.kind == .In_Subquery {
			collect_expr_demands(ds, tmap, e.a, .Whole, depth + 1)
		}
		collect_stmt_demands(ds, e.subquery, tmap)
	}
}

@(private = "file")
flush_main_table_slot :: proc(ds: ^Demand_Set, tbl: Table_Ref, slot: ^Source_Collector, has_from: bool) {
	if slot.facts {
		ds.main.facts = true
		ds.main_doc.facts = true
	}
	if slot.whole {
		if len(tbl.path) == 0 {
			ds.main.whole, ds.main.reason = true, slot.reason if slot.reason != .None else .Identity
			ds.main_doc.whole, ds.main_doc.reason = true, slot.reason if slot.reason != .None else .Identity
		} else {
			add_source_path(ds, &ds.main, tbl.path, nil, .Whole)
			add_source_path(ds, &ds.main_doc, tbl.path, nil, .Whole)
		}
		return
	}
	if len(slot.paths) == 0 {
		// An explicit `FROM`/`JOIN` table with no column references (e.g. `SELECT COUNT(*)`, `SELECT 1`)
		// still needs the document/nested spine to count rows. Framed `ds.main` with empty `tbl.path`
		// stays `.None` so NDJSON/CSV counts record frames without parsing columns.
		if has_from {
			if len(tbl.path) > 0 {
				add_source_path(ds, &ds.main, tbl.path, nil, .Exists, insert_all = true)
			}
			add_source_path(ds, &ds.main_doc, tbl.path, nil, .Exists, insert_all = true)
		}
		return
	}
	for p in slot.paths {
		add_source_path(ds, &ds.main, tbl.path, p.steps, p.grain, insert_all = len(tbl.path) > 0)
		add_source_path(ds, &ds.main_doc, tbl.path, p.steps, p.grain, insert_all = true)
	}
}

@(private = "file")
collect_pivot_demands :: proc(ds: ^Demand_Set, p: ^Pivot_Spec, depth: int) {
	if p == nil || ds.err != nil || depth > ds.max_depth {
		return
	}
	collect_whole_table_ref_demand(ds, p.input, depth + 1)
	collect_expr_demands(ds, nil, p.on_expr, .Whole, depth + 1)
	for ii in p.in_items {
		collect_expr_demands(ds, nil, ii.expr, .Whole, depth + 1)
	}
	for pa in p.aggs {
		collect_expr_demands(ds, nil, pa.expr, .Whole, depth + 1)
	}
	for ge in p.group_by {
		collect_expr_demands(ds, nil, ge, .Whole, depth + 1)
	}
}

@(private = "file")
collect_whole_table_ref_demand :: proc(ds: ^Demand_Set, tbl: ^Table_Ref, depth := 0) {
	if tbl == nil || ds.err != nil || depth > ds.max_depth {
		return
	}
	switch tbl.source {
	case .Main:
		slot := Source_Collector{whole = true, reason = .Whole_Op}
		flush_main_table_slot(ds, tbl^, &slot, true)
	case .Aux:
		if sc := get_aux_collector(ds, tbl.name, tbl.is_uri); sc != nil {
			sc.ref_count += 1
			if len(tbl.path) == 0 {
				sc.whole, sc.reason = true, .Whole_Op
			} else {
				add_source_path(ds, sc, tbl.path, nil, .Whole)
			}
		}
	case .Subquery:
		collect_stmt_demands(ds, tbl.subquery, nil)
	case .Pivot:
		collect_pivot_demands(ds, tbl.pivot, depth)
	case .Unpivot:
		if tbl.unpivot != nil {
			collect_whole_table_ref_demand(ds, tbl.unpivot.input, depth + 1)
		}
	case .Describe, .Summarize:
		collect_whole_table_ref_demand(ds, tbl.meta_src, depth + 1)
	case .Unnest:
		collect_expr_demands(ds, nil, tbl.unnest_expr, .Whole, depth + 1)
		ds.main.whole, ds.main.reason = true, .Whole_Op
		ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
	case .Cte, .Embed:
		ds.main.whole, ds.main.reason = true, .Whole_Op
		ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
	}
}

@(private = "file")
collect_stmt_demands :: proc(ds: ^Demand_Set, stmt: ^Select_Stmt, outer_map: ^Table_Need_Map) {
	if stmt == nil || ds.err != nil {
		return
	}
	for cte in stmt.ctes {
		collect_stmt_demands(ds, cte.query, nil)
	}
	for br in stmt.set_branches {
		collect_stmt_demands(ds, br.stmt, outer_map)
	}

	slots, serr := make([]Source_Collector, stmt.table_count, ds.scratch)
	if serr != nil {
		ds.err = serr
		return
	}
	for &sc in slots {
		sc.paths.allocator = ds.scratch
	}
	tmap := Table_Need_Map{stmt = stmt, outer_map = outer_map, slots = slots, visible_slots = len(slots) if stmt.has_from else 0}

	// Register every referenced aux / URI source even if only COUNT(*) touches it.
	for i in 0 ..< stmt.table_count {
		tbl := stmt_table_at(stmt, i)
		if tbl.source == .Aux {
			if sc := get_aux_collector(ds, tbl.name, tbl.is_uri); sc != nil {
				sc.ref_count += 1
			}
		} else if tbl.source == .Embed && tbl.embed_src != nil && tbl.embed_src.source == .Aux && tbl.embed_src_table < 0 {
			if sc := get_aux_collector(ds, tbl.embed_src.name, tbl.embed_src.is_uri); sc != nil {
				sc.ref_count += 1
			}
		}
	}

	for item in stmt.items {
		switch item.kind {
		case .Star:
			for k in 0 ..< stmt.table_count {
				mark_table_whole(&tmap, k)
			}
		case .Table_Star:
			mark_table_whole(&tmap, item.table_idx)
		case .Expr:
			collect_expr_demands(ds, &tmap, item.expr, .Whole)
		}
	}
	for j, ji in stmt.joins {
		tmap.visible_slots = ji + 2
		collect_expr_demands(ds, &tmap, j.on, .Whole)
	}
	tmap.visible_slots = len(slots) if stmt.has_from else 0
	collect_expr_demands(ds, &tmap, stmt.where_expr, .Whole)
	for ge in stmt.group_by {
		collect_expr_demands(ds, &tmap, ge, .Whole)
	}
	collect_expr_demands(ds, &tmap, stmt.having, .Whole)
	for oi in stmt.order_by {
		if oi.ordinal == 0 {
			collect_expr_demands(ds, &tmap, oi.expr, .Whole)
		}
	}

	// Propagate each table slot's demand backward into its backing source (reverse order so UNNEST/LATERAL
	// slots feed back into preceding tables in `tmap.slots` before those tables flush into `ds`).
	if ds.capture_slots && ds.prog != nil && stmt.table_count > 0 {
		sd, sd_err := make([]query.Source_Demand, stmt.table_count, ds.prog.allocator)
		if sd_err != nil {
			ds.err = sd_err
			return
		}
		stmt.slot_demands = sd
	}
	for i := stmt.table_count - 1; i >= 0; i -= 1 {
		tbl := stmt_table_at(stmt, i)
		slot := &tmap.slots[i]
		// Snapshot this slot's exact row-relative demand into the arena before flushing it backward.
		if ds.capture_slots && i < len(stmt.slot_demands) {
			dem, derr := finalize_collector(slot, ds.prog.allocator)
			if derr != nil {
				ds.err = derr
				return
			}
			stmt.slot_demands[i] = dem
		}

		switch tbl.source {
		case .Main:
			flush_main_table_slot(ds, tbl, slot, stmt.has_from || i > 0)
		case .Aux:
			sc := get_aux_collector(ds, tbl.name, tbl.is_uri)
			if sc != nil {
				if slot.facts { sc.facts = true }
				if slot.whole {
					if len(tbl.path) == 0 {
						sc.whole, sc.reason = true, slot.reason if slot.reason != .None else .Identity
					} else {
						add_source_path(ds, sc, tbl.path, nil, .Whole)
					}
				} else if len(slot.paths) == 0 {
					add_source_path(ds, sc, tbl.path, nil, .Exists, insert_all = true)
				} else {
					for p in slot.paths {
						add_source_path(ds, sc, tbl.path, p.steps, p.grain, insert_all = true)
					}
				}
			}
		case .Cte:
			if slot.facts {
				ds.main.facts = true
				ds.main_doc.facts = true
				if ds.prog != nil { ds.prog.uses_facts = true }
			}
		case .Subquery:
			if slot.facts {
				ds.main.facts = true
				ds.main_doc.facts = true
				if ds.prog != nil { ds.prog.uses_facts = true }
			}
			tmap.visible_slots = i
			collect_stmt_demands(ds, tbl.subquery, &tmap if tbl.is_lateral else nil)
		case .Unnest:
			ue := tbl.unnest_expr
			pushed := false
			if ue != nil && ue.kind == .Path && ue.alias_ref < 0 && !ue.whole_row && is_static_path_expr(ue) && !tbl.with_ordinality && len(tbl.col_aliases) == 0 && !slot.whole && len(slot.paths) > 0 {
				if i == 0 && !ue.is_outer {
					// Standalone `FROM UNNEST(items)` accesses main rows directly.
					for p in slot.paths {
						steps, merr := make([]tape.Step, len(ue.steps) + 1 + len(p.steps), ds.scratch)
						if merr != nil { ds.err = merr; return }
						copy(steps[:len(ue.steps)], ue.steps)
						steps[len(ue.steps)] = tape.All{}
						copy(steps[len(ue.steps) + 1:], p.steps)
						add_source_path(ds, &ds.main, nil, steps, p.grain)
						add_source_path(ds, &ds.main_doc, nil, steps, p.grain, insert_all = true)
					}
				} else {
					for p in slot.paths {
						steps, merr := make([]tape.Step, len(ue.steps) + 1 + len(p.steps), ds.scratch)
						if merr != nil { ds.err = merr; return }
						copy(steps[:len(ue.steps)], ue.steps)
						steps[len(ue.steps)] = tape.All{}
						copy(steps[len(ue.steps) + 1:], p.steps)
						record_slot_access(ds, &tmap, ue.table_idx, ue.is_outer, steps, p.grain)
					}
				}
				pushed = true
			}
			if !pushed {
				if i == 0 {
					main_tmap := Table_Need_Map{outer_map = tmap.outer_map}
					collect_expr_demands(ds, &main_tmap, ue, .Whole)
				} else {
					tmap.visible_slots = i
					collect_expr_demands(ds, &tmap, ue, .Whole)
					tmap.visible_slots = len(slots)
				}
			}
		case .Embed:
			flush_table_embed_demand(ds, stmt, &tmap, i, tbl, slot)
		case .Pivot:
			collect_pivot_demands(ds, tbl.pivot, 0)
		case .Unpivot:
			if tbl.unpivot != nil {
				collect_whole_table_ref_demand(ds, tbl.unpivot.input)
			}
		case .Describe, .Summarize:
			collect_whole_table_ref_demand(ds, tbl.meta_src)
		}
	}
}

@(private)
finalize_collector :: proc(sc: ^Source_Collector, out_alloc: runtime.Allocator) -> (res: query.Source_Demand, err: runtime.Allocator_Error) {
	return query.finalize_need({whole = sc.whole, facts = sc.facts, reason = sc.reason, paths = sc.paths[:]}, out_alloc, facts_only_whole = false), nil
}

@(private = "file")
build_serial_whys :: proc(prog: ^Program, ds: ^Demand_Set, alloc: runtime.Allocator) -> (res: []string, err: runtime.Allocator_Error) {
	pipe_serial := prog.exec_mode == .Pipeline && !is_parallel_algebraic_group(prog) && !is_parallel_stream_limit(prog) && !is_parallel_topk(prog)
	if !pipe_serial && len(ds.extra_serial) == 0 {
		return nil, nil
	}
	s := prog.stmt
	whys := make([dynamic]string, 0, 4 + len(ds.extra_serial), alloc) or_return
	if pipe_serial {
		if len(s.ctes) > 0 { append(&whys, "sql cte") or_return }
		if len(s.set_branches) > 0 { append(&whys, "sql union") or_return }
		if s.from.source != .Main && s.from.source != .Unnest && !table_embed_uses_main(s.from) {
			append(&whys, "sql from aux") or_return
		}
		for j in s.joins {
			if j.kind == .Right { append(&whys, "sql right join") or_return; break }
			if j.kind == .Full  { append(&whys, "sql full join") or_return; break }
		}
		if len(s.group_by) > 0 { append(&whys, "sql group by") or_return }
		if len(s.aggregates) > 0 { append(&whys, "sql aggregate") or_return }
		if s.has_windows { append(&whys, "sql window") or_return }
		if s.has_expr_subquery { append(&whys, "sql subquery") or_return }
		if s.is_distinct { append(&whys, "sql distinct") or_return }
		if len(s.order_by) > 0 { append(&whys, "sql order by") or_return }
		if s.has_limit || s.has_offset { append(&whys, "sql limit") or_return }
		if len(whys) == 0 { append(&whys, "sql pipeline") or_return }
	}
	for ew in ds.extra_serial {
		if !in_name_list(whys[:], ew) {
			append(&whys, ew) or_return
		}
	}
	return whys[:], nil
}

@(private = "file")
is_simple_aux_scan :: proc "contextless" (b: ^Select_Stmt) -> bool {
	if b == nil || !b.has_from || b.from.source != .Aux || len(b.from.path) > 0 {
		return false
	}
	return len(b.joins) == 0 && b.where_expr == nil && !b.has_aggregates && !b.has_windows && !b.has_expr_subquery &&
		len(b.group_by) == 0 && b.having == nil && !b.is_distinct && len(b.order_by) == 0 && len(b.ctes) == 0
}

@(private = "file")
note_aux_record_bound :: proc(ds: ^Demand_Set, name: string, cap: u64) {
	for &sc in ds.aux {
		if sc.name == name {
			sc.bounded_refs += 1
			if !sc.has_bound || cap > sc.max_records {
				sc.max_records = cap
				sc.has_bound = true
			}
			return
		}
	}
}

@(private = "file")
apply_root_aux_record_caps :: proc(ds: ^Demand_Set, s: ^Select_Stmt) {
	if s == nil || len(s.ctes) > 0 || len(ds.embeds) > 0 || len(ds.aux) == 0 || ds.has_param || (ds.prog != nil && len(ds.prog.embeds) > 0) {
		return
	}
	if len(s.set_branches) > 0 {
		if len(s.set_order_by) > 0 || !s.has_set_limit || s.set_limit_param != "" || s.set_offset_param != "" || s.set_limit < 0 {
			return
		}
		for br in s.set_branches {
			if br.op != .Union_All {
				return
			}
		}
		lim := u64(s.set_limit)
		off := u64(s.set_offset) if (s.has_set_offset && s.set_offset > 0) else 0
		if off > max(u64) - lim {
			return
		}
		outer_cap := off + lim
		total := 1 + len(s.set_branches)
		for bi in 0 ..< total {
			b := s if bi == 0 else s.set_branches[bi - 1].stmt
			if !is_simple_aux_scan(b) || (bi > 0 && len(b.set_branches) > 0) {
				continue
			}
			if b.limit_param != "" || b.offset_param != "" {
				continue
			}
			blim := outer_cap
			if b.has_limit && b.limit >= 0 {
				blim = min(blim, u64(b.limit))
			}
			boff := u64(b.offset) if (b.has_offset && b.offset > 0) else 0
			if boff > max(u64) - blim {
				continue
			}
			note_aux_record_bound(ds, b.from.name, boff + blim)
		}
		return
	}
	if is_simple_aux_scan(s) && s.has_limit && s.limit_param == "" && s.offset_param == "" && s.limit >= 0 {
		lim := u64(s.limit)
		off := u64(s.offset) if (s.has_offset && s.offset > 0) else 0
		if off <= max(u64) - lim {
			note_aux_record_bound(ds, s.from.name, off + lim)
		}
	}
}

@(private = "file")
install_aux_demands :: proc(plan: ^query.Plan, ds: ^Demand_Set, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	if len(ds.aux) == 0 {
		return nil
	}
	entries := make([]query.Named_Demand, len(ds.aux), scratch) or_return
	for &sc, i in ds.aux {
		dem := finalize_collector(&sc, out_alloc) or_return
		has_cap := sc.has_bound && sc.ref_count > 0 && sc.bounded_refs == sc.ref_count
		entries[i] = {
			name            = sc.name,
			demand          = dem,
			is_uri          = sc.is_uri,
			has_max_records = has_cap,
			max_records     = sc.max_records if has_cap else 0,
		}
	}
	if err := query.set_aux_demands(plan, entries); err != nil {
		for &e in entries {
			query.destroy_source_demand(&e.demand)
		}
		return err
	}
	return nil
}

@(private)
build_plans :: proc(prog: ^Program) -> runtime.Allocator_Error {
	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, prog.backing, prog.backing, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	ds := Demand_Set{prog = prog, scratch = scratch, capture_slots = true, max_depth = DEFAULT_MAX_DEPTH}
	ds.main.paths.allocator = scratch
	ds.main_doc.paths.allocator = scratch
	ds.aux.allocator = scratch
	ds.embeds.allocator = scratch
	ds.extra_serial.allocator = scratch
	collect_stmt_demands(&ds, prog.stmt, nil)
	if ds.err != nil {
		return ds.err
	}
	apply_root_aux_record_caps(&ds, prog.stmt)

	// Framed records that expand into multiple tuples inside a stateful streaming pipeline cannot safely
	// roll back tuple #0 if tuple #1 taints on a partial document; request whole framed records for those.
	if is_stateful_multi_row_pipeline(prog) {
		ds.main.whole = true
		if ds.main.reason == .None {
			ds.main.reason = .Whole_Op
		}
	}

	// 1. Record-level plan (`prog.plan`): for framed records (NDJSON, CSV, TSV) and single-object documents.
	if ds.main.facts || ds.main_doc.facts {
		prog.uses_facts = true
	}
	rec_plan := query.Plan{allocator = prog.backing}
	rec_ok := false
	defer if !rec_ok {
		query.destroy_plan(&rec_plan)
	}
	rec_plan.main = finalize_collector(&ds.main, prog.backing) or_return
	install_aux_demands(&rec_plan, &ds, scratch, prog.backing) or_return
	rec_plan.embeds = query.clone_embed_summaries(ds.embeds[:], prog.backing) or_return
	rec_plan.serial_why = build_serial_whys(prog, &ds, prog.backing) or_return
	extract_record_hints(prog, &rec_plan, scratch, prog.backing) or_return

	// 2. Document-level plan (`prog.doc_plan`): for unframed `.Single` JSON/YAML/CBOR arrays.
	doc_plan := query.Plan{allocator = prog.backing}
	doc_ok := false
	defer if !doc_ok {
		query.destroy_plan(&doc_plan)
	}
	doc_plan.main = finalize_collector(&ds.main_doc, prog.backing) or_return
	install_aux_demands(&doc_plan, &ds, scratch, prog.backing) or_return
	doc_plan.embeds = query.clone_embed_summaries(ds.embeds[:], prog.backing) or_return
	doc_plan.serial_why = build_serial_whys(prog, &ds, prog.backing) or_return
	extract_doc_hints(prog, &ds, &doc_plan, scratch, prog.backing) or_return

	if rec_plan.main.facts || doc_plan.main.facts {
		prog.uses_facts = true
	}

	prog.plan = rec_plan
	prog.doc_plan = doc_plan
	rec_ok = true
	doc_ok = true
	return nil
}
