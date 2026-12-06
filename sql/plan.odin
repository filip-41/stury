package sql

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// `query.Plan` demand extraction (main + aux + URIs + embeds), Hints 1/2/3 (`sql_nulls`),
// `static_paths` for `check --filter`, and `compose_sql_plan` for `~sql(...)` embeds.

@(private = "file")
MAX_PLAN_RAW_PATHS :: query.MAX_DEMAND_PATHS * 4

@(private = "file")
Source_Collector :: struct {
	name:   string,
	is_uri: bool,
	whole:  bool,
	facts:  bool,
	reason: query.Whole_Reason,
	paths:  [dynamic]query.Demand_Path,
}

@(private = "file")
Demand_Set :: struct {
	prog:           ^Program,
	scratch:        runtime.Allocator,
	max_depth:      int,
	main:           Source_Collector, // record-level paths (framed rows)
	main_doc:       Source_Collector, // document-level paths (unframed single docs / arrays)
	aux:            [dynamic]Source_Collector,
	embeds:         [dynamic]query.Embed_Plan_Summary,
	extra_serial:   [dynamic]string,
	from_embed_sp:  query.Per_Element_Split, // inherited Hint 1 split from `FROM ~jq(...)`/`FROM ~jsonpath(...)`
	has_from_split: bool,
	capture_slots:  bool,
	err:            runtime.Allocator_Error,
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
merge_source_demand_into :: proc(ds: ^Demand_Set, sc: ^Source_Collector, prefix: []tape.Step, sd: ^query.Source_Demand) {
	if ds.err != nil || sc == nil || sd == nil {
		return
	}
	if sd.facts {
		sc.facts = true
	}
	switch sd.mode {
	case .None:
	case .Whole:
		if len(prefix) == 0 {
			sc.whole = true
			if sc.reason == .None {
				sc.reason = sd.reason if sd.reason != .None else .Whole_Op
			}
		} else {
			add_source_path(ds, sc, prefix, nil, .Whole)
		}
	case .Partial:
		for p in sd.paths {
			add_source_path(ds, sc, prefix, p.steps, p.grain)
		}
	}
}

@(private = "file")
add_serial_why :: proc(ds: ^Demand_Set, why: string) {
	if why == "" || in_name_list(ds.extra_serial[:], why) {
		return
	}
	if _, err := append(&ds.extra_serial, why); err != nil {
		ds.err = err
	}
}

@(private = "file")
record_embed_summary :: proc(
	ds: ^Demand_Set,
	ep: ^query.Embed_Program,
	role: query.Embed_Role,
	target: string,
	inner: ^query.Plan,
) {
	if ds.err != nil || ep == nil || inner == nil {
		return
	}
	// Deduplicate identical summaries so repeated visits never bloat `--explain`.
	for ex in ds.embeds {
		if ex.lang == ep.lang && ex.role == role && ex.target == target && ex.src_brief == ep.src_brief {
			return
		}
	}
	s := query.Embed_Plan_Summary{
		lang      = ep.lang,
		role      = role,
		target    = target,
		src_brief = ep.src_brief,
		demand    = query.clone_source_demand(inner.main, ds.scratch),
	}
	if len(inner.serial_why) > 0 {
		sw, serr := make([]string, len(inner.serial_why), ds.scratch)
		if serr != nil { ds.err = serr; return }
		copy(sw, inner.serial_why)
		s.serial_why = sw
	}
	if len(inner.embeds) > 0 {
		kids, kerr := query.clone_embed_summaries(inner.embeds, ds.scratch)
		if kerr != nil { ds.err = kerr; return }
		s.children = kids
	}
	if _, aerr := append(&ds.embeds, s); aerr != nil {
		ds.err = aerr
	}
}

// Per-table scratch demand collector for statements with joins, UNNEST, LATERAL, or embedded tables.
@(private = "file")
Table_Need_Map :: struct {
	stmt:          ^Select_Stmt,
	outer_map:     ^Table_Need_Map,
	slots:         []Source_Collector,
	visible_slots: int, // number of leading slots visible to the currently analyzed LATERAL child
}

@(private = "file")
mark_table_whole :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, ti: int) {
	if tmap == nil || ti < 0 || ti >= len(tmap.slots) {
		return
	}
	tmap.slots[ti].whole = true
	tmap.slots[ti].reason = .Identity
	_ = ds
}

// Resolves `outer_idx` into the exact `(Table_Need_Map, slot_index)` along the nested `LATERAL` chain,
// matching `build_outer_tables`'s `[ancestors..., preceding_local...]` layout.
@(private = "file")
outer_slot_at :: proc(tmap: ^Table_Need_Map, outer_idx: int) -> ^Source_Collector {
	if tmap == nil || tmap.outer_map == nil || outer_idx < 0 {
		return nil
	}
	// Walk up `outer_map` chain to collect maps in outermost-to-innermost order.
	chain: [64]^Table_Need_Map
	n := 0
	for cur := tmap.outer_map; cur != nil && n < len(chain); cur = cur.outer_map {
		chain[n] = cur
		n += 1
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
record_slot_access :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, ti: int, is_outer: bool, steps: []tape.Step, grain: tape.Grain) {
	if is_outer {
		if ti < 0 {
			for cur := tmap.outer_map if tmap != nil else nil; cur != nil; cur = cur.outer_map {
				lim := min(cur.visible_slots, len(cur.slots))
				for k in 0 ..< lim {
					add_source_path(ds, &cur.slots[k], nil, steps, grain)
				}
			}
			return
		}
		if sc := outer_slot_at(tmap, ti); sc != nil {
			add_source_path(ds, sc, nil, steps, grain)
		}
		return
	}
	if tmap == nil {
		add_source_path(ds, &ds.main, nil, steps, grain)
		add_source_path(ds, &ds.main_doc, nil, steps, grain, insert_all = true)
		return
	}
	if ti < 0 {
		for k in 0 ..< len(tmap.slots) {
			add_source_path(ds, &tmap.slots[k], nil, steps, grain)
		}
		// Unqualified paths inside a LATERAL subquery may fall back to visible outer scopes.
		for cur := tmap.outer_map; cur != nil; cur = cur.outer_map {
			lim := min(cur.visible_slots, len(cur.slots))
			for k in 0 ..< lim {
				add_source_path(ds, &cur.slots[k], nil, steps, grain)
			}
		}
		return
	}
	if ti >= len(tmap.slots) {
		return
	}
	add_source_path(ds, &tmap.slots[ti], nil, steps, grain)
}

@(private = "file")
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
	case .Literal, .Param:
	case .Path:
		if e.alias_ref >= 0 {
			return
		}
		if e.whole_row {
			if e.is_outer {
				if sc := outer_slot_at(tmap, e.table_idx); sc != nil {
					sc.whole, sc.reason = true, .Identity
				}
			} else if tmap != nil && e.table_idx >= 0 && e.table_idx < len(tmap.slots) {
				tmap.slots[e.table_idx].whole = true
				tmap.slots[e.table_idx].reason = .Identity
			}
			return
		}
		record_slot_access(ds, tmap, e.table_idx, e.is_outer, e.steps, grain)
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
	case .Embed, .Array_Embed, .Exists_Embed:
		collect_scalar_embed_demand(ds, tmap, e, grain, depth + 1)
	}
}

@(private = "file")
collect_scalar_embed_demand :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, e: ^Expr, grain: tape.Grain, depth: int) {
	if ds.prog == nil || e.embed_idx < 0 || e.embed_idx >= len(ds.prog.embeds) {
		collect_expr_demands(ds, tmap, e.a, .Whole, depth)
		return
	}
	ep := &ds.prog.embeds[e.embed_idx]
	// For `.Exists_Embed` (`EXISTS(~...)`) or `~... IS [NOT] NULL` (`grain == .Exists`),
	// pass `Partial [{steps = nil, grain = .Exists}]` (NEVER `.None`!) so `~jq('.', payload) IS NOT NULL`
	// still demands `payload` with `.Exists` grain instead of dropping it!
	exists_path := [1]query.Demand_Path{{steps = nil, grain = .Exists}}
	out_need := query.Source_Demand{mode = .Whole, reason = .Identity}
	if e.kind == .Exists_Embed || grain == .Exists {
		out_need = {mode = .Partial, paths = exists_path[:]}
	}
	inner_plan: query.Plan
	composed := false
	if ep.provider.compose_plan != nil {
		inner_plan, composed = ep.provider.compose_plan(ep.provider.ctx, ep.handle, out_need, nil, ds.scratch)
	}
	defer if composed {
		query.destroy_plan(&inner_plan)
	}

	target_label := "."
	target_ti := 0
	target_outer := false
	target_prefix: []tape.Step
	can_prefix := false
	if e.a == nil {
		can_prefix = true
	} else if e.a.kind == .Path && e.a.alias_ref < 0 && e.a.table_idx >= 0 {
		if e.a.whole_row {
			target_ti = e.a.table_idx
			target_outer = e.a.is_outer
			can_prefix = true
		} else if is_static_path_expr(e.a) {
			target_ti = e.a.table_idx
			target_outer = e.a.is_outer
			target_prefix = e.a.steps
			can_prefix = true
			if len(e.a.parts) > 0 && e.a.parts[len(e.a.parts) - 1].kind == .Name {
				target_label = e.a.parts[len(e.a.parts) - 1].name
			}
		}
	}

	if !composed {
		if e.a == nil {
			if tmap != nil && len(tmap.slots) > 0 {
				tmap.slots[0].whole = true
				tmap.slots[0].reason = .Whole_Op
			}
		} else {
			collect_expr_demands(ds, tmap, e.a, .Whole, depth)
		}
		return
	}

	for sw in inner_plan.serial_why {
		add_serial_why(ds, sw)
	}
	for &au in inner_plan.aux {
		asc := get_aux_collector(ds, au.name, au.is_uri)
		merge_source_demand_into(ds, asc, nil, &au.demand)
	}
	record_embed_summary(ds, ep, .Scalar, target_label, &inner_plan)

	if !can_prefix {
		if inner_plan.main.facts {
			ds.main.facts = true
			ds.main_doc.facts = true
			if ds.prog != nil {
				ds.prog.uses_facts = true
			}
		}
		collect_expr_demands(ds, tmap, e.a, .Whole, depth)
		return
	}
	if target_outer {
		if sc := outer_slot_at(tmap, target_ti); sc != nil {
			merge_source_demand_into(ds, sc, target_prefix, &inner_plan.main)
		}
		return
	}
	if tmap == nil || target_ti < 0 || target_ti >= len(tmap.slots) {
		merge_source_demand_into(ds, &ds.main, target_prefix, &inner_plan.main)
		merge_source_demand_into(ds, &ds.main_doc, target_prefix, &inner_plan.main)
		return
	}
	merge_source_demand_into(ds, &tmap.slots[target_ti], target_prefix, &inner_plan.main)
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
		// still needs the document/nested spine to count rows! Framed `ds.main` with empty `tbl.path`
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
collect_stmt_demands :: proc(ds: ^Demand_Set, stmt: ^Select_Stmt, outer_map: ^Table_Need_Map) {
	if stmt == nil || ds.err != nil {
		return
	}
	for cte in stmt.ctes {
		collect_stmt_demands(ds, cte.query, nil)
	}

	slots, serr := make([]Source_Collector, stmt.table_count, ds.scratch)
	if serr != nil {
		ds.err = serr
		return
	}
	for &sc in slots {
		sc.paths.allocator = ds.scratch
	}
	tmap := Table_Need_Map{stmt = stmt, outer_map = outer_map, slots = slots}

	// Ensure every referenced aux / URI source has an entry even if only COUNT(*) touches it.
	for i in 0 ..< stmt.table_count {
		tbl := stmt_table_at(stmt, i)
		if tbl.source == .Aux {
			_ = get_aux_collector(ds, tbl.name, tbl.is_uri)
		} else if tbl.source == .Embed && tbl.embed_src != nil && tbl.embed_src.source == .Aux && tbl.embed_src_table < 0 {
			_ = get_aux_collector(ds, tbl.embed_src.name, tbl.embed_src.is_uri)
		}
	}

	for item in stmt.items {
		switch item.kind {
		case .Star:
			for k in 0 ..< stmt.table_count {
				mark_table_whole(ds, &tmap, k)
			}
		case .Table_Star:
			mark_table_whole(ds, &tmap, item.table_idx)
		case .Expr:
			collect_expr_demands(ds, &tmap, item.expr, .Whole)
		}
	}
	for j in stmt.joins {
		collect_expr_demands(ds, &tmap, j.on, .Whole)
	}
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
	// slots feed back into preceding tables in `tmap.slots` before those tables flush into `ds`!).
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
				if i == 0 && ue != nil && ue.kind == .Path && !ue.is_outer && len(ue.steps) > 0 {
					add_source_path(ds, &ds.main, nil, ue.steps, .Whole)
					add_source_path(ds, &ds.main_doc, nil, ue.steps, .Whole, insert_all = true)
				} else {
					collect_expr_demands(ds, &tmap, ue, .Whole)
				}
			}
		case .Embed:
			flush_table_embed_demand(ds, stmt, &tmap, i, tbl, slot)
		}
	}
}

@(private = "file")
flush_table_embed_demand :: proc(
	ds: ^Demand_Set,
	stmt: ^Select_Stmt,
	tmap: ^Table_Need_Map,
	slot_idx: int,
	tbl: Table_Ref,
	slot: ^Source_Collector,
) {
	if ds.prog == nil || tbl.embed_idx < 0 || tbl.embed_idx >= len(ds.prog.embeds) {
		return
	}
	ep := &ds.prog.embeds[tbl.embed_idx]
	eff_slot := slot
	unwrapped_slot: Source_Collector
	if len(tbl.col_aliases) == 1 {
		unwrapped_slot = {
			whole  = slot.whole,
			reason = slot.reason,
			facts  = slot.facts,
		}
		unwrapped_slot.paths.allocator = ds.scratch
		alias_col := tbl.col_aliases[0]
		if !unwrapped_slot.whole {
			for p in slot.paths {
				if len(p.steps) == 0 {
					unwrapped_slot.whole, unwrapped_slot.reason = true, .Whole_Op
					break
				}
				if nm, is_nm := p.steps[0].(tape.Name); is_nm && ascii_eq_fold(string(nm), alias_col) {
					if len(p.steps) == 1 {
						unwrapped_slot.whole, unwrapped_slot.reason = true, .Whole_Op
						break
					}
					if _, aerr := append(&unwrapped_slot.paths, query.Demand_Path{
						steps = p.steps[1:],
						grain = p.grain,
						limit = p.limit,
					}); aerr != nil {
						ds.err = aerr
						return
					}
				}
			}
		}
		eff_slot = &unwrapped_slot
	}
	row_need, rerr := finalize_collector(eff_slot, ds.scratch)
	if rerr != nil {
		ds.err = rerr
		return
	}
	// Table embeds (e.g. `SELECT COUNT(*) FROM ~jq('.')`) still need element existence even when no columns are selected.
	exists_path := [1]query.Demand_Path{{steps = nil, grain = .Exists}}
	if row_need.mode == .None {
		row_need = {mode = .Partial, paths = exists_path[:], facts = row_need.facts}
	}
	inner_plan: query.Plan
	composed := false
	if ep.provider.compose_plan != nil {
		inner_plan, composed = ep.provider.compose_plan(ep.provider.ctx, ep.handle, row_need, nil, ds.scratch)
	}
	defer if composed {
		query.destroy_plan(&inner_plan)
	}

	// Correlated `JOIN LATERAL ~<lang>('...', alias[.path])` feeds back into preceding slot `tbl.embed_src_table`!
	if tbl.is_lateral && tbl.embed_src_table >= 0 && tmap != nil && tbl.embed_src_table < len(tmap.slots) {
		target_prefix := tbl.embed_src.path if tbl.embed_src != nil else nil
		target_sc := &tmap.slots[tbl.embed_src_table]
		if !composed {
			target_sc.whole, target_sc.reason = true, .Whole_Op
			return
		}
		merge_source_demand_into(ds, target_sc, target_prefix, &inner_plan.main)
		for &au in inner_plan.aux {
			asc := get_aux_collector(ds, au.name, au.is_uri)
			merge_source_demand_into(ds, asc, nil, &au.demand)
		}
		for sw in inner_plan.serial_why {
			add_serial_why(ds, sw)
		}
		record_embed_summary(ds, ep, .Table, tbl.alias, &inner_plan)
		return
	}

	target_prefix: []tape.Step
	target_label := "main"
	is_main_src := true
	aux_sc: ^Source_Collector
	if tbl.embed_src != nil {
		target_prefix = tbl.embed_src.path
		if tbl.embed_src.source == .Aux {
			aux_sc = get_aux_collector(ds, tbl.embed_src.name, tbl.embed_src.is_uri)
			target_label = tbl.embed_src.name
			is_main_src = false
		}
	}
	if !composed {
		if is_main_src {
			ds.main.whole, ds.main.reason = true, .Whole_Op
			ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
		} else if aux_sc != nil {
			aux_sc.whole, aux_sc.reason = true, .Whole_Op
		}
		return
	}

	if is_main_src {
		merge_source_demand_into(ds, &ds.main, target_prefix, &inner_plan.main)
		merge_source_demand_into(ds, &ds.main_doc, target_prefix, &inner_plan.main)
	} else {
		merge_source_demand_into(ds, aux_sc, target_prefix, &inner_plan.main)
	}
	for &au in inner_plan.aux {
		asc := get_aux_collector(ds, au.name, au.is_uri)
		merge_source_demand_into(ds, asc, nil, &au.demand)
	}
	for sw in inner_plan.serial_why {
		add_serial_why(ds, sw)
	}
	record_embed_summary(ds, ep, .Table, target_label, &inner_plan)

	// Inherit Hint 1 `Per_Element_Split` for top-level `FROM ~jq('.items[]')` / `FROM ~jsonpath('$.orders[*]')`
	// ONLY when there is no 1-column wrapping alias and the inner split is pure (`has_each == true`, no post-filter).
	if stmt == ds.prog.stmt && slot_idx == 0 && is_main_src && len(target_prefix) == 0 && len(tbl.col_aliases) == 0 &&
	   inner_plan.hints.split.kind == .Stream && inner_plan.hints.split.has_each {
		sp := inner_plan.hints.split
		pfx, perr := slice.clone(sp.prefix, ds.scratch)
		if perr != nil { ds.err = perr; return }
		ds.from_embed_sp = {
			kind        = .Stream,
			prefix      = pfx,
			each_demand = query.clone_source_demand(sp.each_demand, ds.scratch),
			has_each    = true,
		}
		ds.has_from_split = true
	}
}

@(private = "file")
finalize_collector :: proc(sc: ^Source_Collector, out_alloc: runtime.Allocator) -> (res: query.Source_Demand, err: runtime.Allocator_Error) {
	if sc.whole {
		return query.whole_demand(sc.facts, sc.reason if sc.reason != .None else .Identity), nil
	}
	if len(sc.paths) == 0 {
		return {mode = .None, facts = sc.facts, allocator = out_alloc}, nil
	}
	return query.finalize_source_demand(sc.paths[:], sc.facts, out_alloc), nil
}

@(private = "file")
build_serial_whys :: proc(prog: ^Program, ds: ^Demand_Set, alloc: runtime.Allocator) -> (res: []string, err: runtime.Allocator_Error) {
	pipe_serial := prog.exec_mode == .Pipeline && !is_parallel_algebraic_group(prog) && !is_parallel_stream_limit(prog)
	if !pipe_serial && len(ds.extra_serial) == 0 {
		return nil, nil
	}
	s := prog.stmt
	whys := make([dynamic]string, 0, 4 + len(ds.extra_serial), alloc) or_return
	if pipe_serial {
		if len(s.ctes) > 0 { append(&whys, "sql cte") or_return }
		if s.from.source != .Main && s.from.source != .Unnest && !table_embed_uses_main(s.from) {
			append(&whys, "sql from aux") or_return
		}
		for j in s.joins {
			if j.kind == .Right { append(&whys, "sql right join") or_return; break }
			if j.kind == .Full  { append(&whys, "sql full join") or_return; break }
		}
		if len(s.group_by) > 0 { append(&whys, "sql group by") or_return }
		if len(s.aggregates) > 0 { append(&whys, "sql aggregate") or_return }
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
install_aux_demands :: proc(plan: ^query.Plan, ds: ^Demand_Set, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	if len(ds.aux) == 0 {
		return nil
	}
	entries := make([]query.Named_Demand, len(ds.aux), scratch) or_return
	for &sc, i in ds.aux {
		dem := finalize_collector(&sc, out_alloc) or_return
		entries[i] = {name = sc.name, demand = dem, is_uri = sc.is_uri}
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

	// 1. Record-level plan (`prog.plan`): for framed records (NDJSON, CSV, TSV) and single-object documents.
	// Framed records that expand into multiple tuples inside a stateful streaming pipeline cannot safely
	// roll back tuple #0 if tuple #1 taints on a partial document; request whole framed records for those.
	if is_stateful_multi_row_pipeline(prog) {
		ds.main.whole = true
		if ds.main.reason == .None {
			ds.main.reason = .Whole_Op
		}
	}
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

@(private = "file")
is_static_path_expr :: proc "contextless" (e: ^Expr) -> bool {
	if e == nil || e.kind != .Path || len(e.steps) == 0 || e.whole_row {
		return false
	}
	for s in e.steps {
		#partial switch _ in s {
		case tape.Name, tape.Index:
		case:
			return false
		}
	}
	return true
}

@(private = "file")
extract_record_hints :: proc(prog: ^Program, plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	s := prog.stmt
	if prog.exec_mode != .Row_Stream || s.from.source != .Main || len(s.from.path) > 0 || len(s.joins) > 0 {
		return nil
	}

	// Hint 2: `Projection_Template` for `SELECT col1, nested.col2 AS alias FROM _` with no WHERE.
	if s.where_expr == nil && len(s.items) > 0 {
		all_static := true
		for item in s.items {
			if item.kind != .Expr || !is_static_path_expr(item.expr) {
				all_static = false
				break
			}
		}
		if all_static {
			fields := make([]query.Projection_Field, len(s.items), out_alloc) or_return
			for item, i in s.items {
				cloned, cerr := slice.clone(item.expr.steps, out_alloc)
				if cerr != nil {
					for j in 0 ..< i {
						delete(fields[j].path, out_alloc)
					}
					delete(fields, out_alloc)
					return cerr
				}
				fields[i] = {key = item.alias, path = cloned}
			}
			plan.hints.projection = {shape = .Object, omit_absent = false, fields = fields}
			return nil
		}
	}

	// Hint 3: `Conditional_Whole` for `SELECT * FROM _ WHERE <pred>`.
	if prog.is_select_star && s.where_expr != nil {
		pds := Demand_Set{prog = prog, scratch = scratch, max_depth = DEFAULT_MAX_DEPTH}
		pds.main.paths.allocator = scratch
		pds.main_doc.paths.allocator = scratch
		pds.aux.allocator = scratch
		pds.embeds.allocator = scratch
		pds.extra_serial.allocator = scratch
		slots := make([]Source_Collector, 1, scratch) or_return
		slots[0].paths.allocator = scratch
		ptmap := Table_Need_Map{stmt = s, slots = slots}
		collect_expr_demands(&pds, &ptmap, s.where_expr, .Whole)
		if pds.err != nil {
			return pds.err
		}
		pdem := finalize_collector(&slots[0], out_alloc) or_return
		if pdem.mode == .Partial {
			plan.hints.conditional.active = true
			plan.hints.conditional.pred_demand = pdem
			if cmp, np, ok := extract_sql_simple_compare(s.where_expr, out_alloc); ok {
				plan.hints.conditional.cmp = cmp
				plan.hints.conditional.num_pred = np
			}
		} else {
			query.destroy_source_demand(&pdem)
		}
	}
	return nil
}

@(private = "file")
flip_compare_op :: proc "contextless" (op: query.Compare_Op) -> query.Compare_Op {
	#partial switch op {
	case .Lt: return .Gt
	case .Le: return .Ge
	case .Gt: return .Lt
	case .Ge: return .Le
	}
	return op
}

@(private = "file")
extract_sql_simple_compare :: proc(e: ^Expr, out_alloc: runtime.Allocator) -> (cmp: query.Simple_Compare, np: query.Numeric_Pred, ok: bool) {
	if e == nil || e.kind != .Binary {
		return {}, {}, false
	}
	op: query.Compare_Op
	#partial switch e.binary_op {
	case .Eq: op = .Eq
	case .Ne: op = .Ne
	case .Lt: op = .Lt
	case .Le: op = .Le
	case .Gt: op = .Gt
	case .Ge: op = .Ge
	case:
		return {}, {}, false
	}
	path_e, lit_e: ^Expr
	if is_static_path_expr(e.a) && e.b != nil && e.b.kind == .Literal && e.b.lit_num_raw == "" {
		path_e, lit_e = e.a, e.b
	} else if is_static_path_expr(e.b) && e.a != nil && e.a.kind == .Literal && e.a.lit_num_raw == "" {
		path_e, lit_e = e.b, e.a
		op = flip_compare_op(op)
	} else {
		return {}, {}, false
	}
	lt := query.type_of(lit_e.literal)
	if lt == .Null || lt == .Absent || lt == .Array || lt == .Object {
		return {}, {}, false
	}
	cloned, cerr := slice.clone(path_e.steps, out_alloc)
	if cerr != nil {
		return {}, {}, false
	}
	cmp = {path = cloned, op = op, sql_nulls = true, literal = lit_e.literal}
	if lt == .Number && len(path_e.steps) == 1 {
		if nm, is_name := path_e.steps[0].(tape.Name); is_name {
			if iv, iok := query.as_i64(lit_e.literal); iok {
				np = {active = true, field = string(nm), op = op, rhs_i64 = iv, rhs_f64 = f64(iv), rhs_is_int = true, sql_nulls = true}
			} else {
				np = {active = true, field = string(nm), op = op, rhs_f64 = query.as_f64(lit_e.literal), rhs_is_int = false, sql_nulls = true}
			}
		}
	}
	return cmp, np, true
}

@(private = "file")
extract_doc_hints :: proc(prog: ^Program, ds: ^Demand_Set, doc_plan: ^query.Plan, scratch, out_alloc: runtime.Allocator) -> runtime.Allocator_Error {
	if prog.exec_mode != .Row_Stream && prog.exec_mode != .Row_Stream_With_Aux {
		return nil
	}
	s := prog.stmt
	if s.from.source == .Embed {
		if ds.has_from_split && len(s.joins) == 0 && prog.exec_mode == .Row_Stream {
			pfx := slice.clone(ds.from_embed_sp.prefix, out_alloc) or_return
			doc_plan.hints.split = {
				kind        = .Stream,
				prefix      = pfx,
				each_demand = query.clone_source_demand(ds.from_embed_sp.each_demand, out_alloc),
				has_each    = true,
			}
		}
		return nil
	}
	if s.from.source != .Main {
		return nil
	}
	// Hint 1: `Per_Element_Split` over root array (or `FROM input.prefix` array) for single-document JSON/CBOR!
	prefix: []tape.Step
	if len(s.from.path) > 0 {
		prefix = slice.clone(s.from.path, out_alloc) or_return
	}
	each_d: query.Source_Demand
	if len(s.slot_demands) > 0 {
		each_d = query.clone_source_demand(s.slot_demands[0], out_alloc)
	}
	_ = scratch
	doc_plan.hints.split = {
		kind        = .Stream,
		prefix      = prefix,
		each_demand = each_d,
		has_each    = true,
	}
	return nil
}

// Extracts deduplicated static main-source column/path accesses from `prog` for `stury check --filter`,
// including paths across `FROM ~jq(...)` / `FROM ~jsonpath(...)`, scalar `~<lang>('...', col)`, and `UNNEST(o.items)`.
// Caller frees the returned slice with `query.destroy_demand_paths(paths, allocator)`.
@(require_results)
static_paths :: proc(prog: ^Program, allocator := context.allocator) -> (paths: []query.Demand_Path, err: runtime.Allocator_Error) {
	if prog == nil || prog.stmt == nil {
		return nil, nil
	}
	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	raw := make([dynamic]query.Demand_Path, 0, 16, scratch) or_return
	collect_static_stmt(prog, &raw, prog.stmt, scratch, 0) or_return
	if len(raw) == 0 {
		return nil, nil
	}

	kept := make([dynamic]query.Demand_Path, 0, len(raw), scratch) or_return
	for p in raw {
		if len(p.steps) == 0 {
			continue
		}
		dup := false
		for k in kept {
			if tape.steps_equal(k.steps, p.steps) {
				dup = true
				break
			}
		}
		if !dup {
			append(&kept, p) or_return
		}
	}
	if len(kept) == 0 {
		return nil, nil
	}
	out := make([]query.Demand_Path, len(kept), allocator) or_return
	for p, i in kept {
		cloned, cerr := slice.clone(p.steps, allocator)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out[j].steps, allocator)
			}
			delete(out, allocator)
			return nil, cerr
		}
		out[i] = {steps = cloned, grain = .Whole}
	}
	return out, nil
}

@(private = "file")
collect_static_stmt :: proc(prog: ^Program, out: ^[dynamic]query.Demand_Path, stmt: ^Select_Stmt, scratch: runtime.Allocator, depth: int) -> runtime.Allocator_Error {
	if stmt == nil || depth > DEFAULT_MAX_DEPTH {
		return nil
	}
	for cte in stmt.ctes {
		collect_static_stmt(prog, out, cte.query, scratch, depth + 1) or_return
	}

	has_t0_prefix := false
	t0_prefix: []tape.Step
	t0_wrap_col := ""
	if stmt.from.source == .Main {
		has_t0_prefix = true
		t0_prefix = stmt.from.path
	} else if stmt.from.source == .Embed && table_embed_uses_main(stmt.from) && stmt.from.embed_idx >= 0 && stmt.from.embed_idx < len(prog.embeds) {
		ep := &prog.embeds[stmt.from.embed_idx]
		base_pfx := stmt.from.embed_src.path if stmt.from.embed_src != nil else nil
		if len(stmt.from.col_aliases) == 1 {
			t0_wrap_col = stmt.from.col_aliases[0]
		}
		if ep.provider.static_paths != nil {
			ep_paths := ep.provider.static_paths(ep.provider.ctx, ep.handle, scratch) or_return
			for ep_p in ep_paths {
				if len(ep_p.steps) == 0 { continue }
				comb := make([]tape.Step, len(base_pfx) + len(ep_p.steps), scratch) or_return
				copy(comb[:len(base_pfx)], base_pfx)
				copy(comb[len(base_pfx):], ep_p.steps)
				append(out, query.Demand_Path{steps = comb, grain = .Whole}) or_return
			}
		}
		if ep.provider.output_prefix != nil {
			opfx, ok := ep.provider.output_prefix(ep.provider.ctx, ep.handle, scratch) or_return
			if ok {
				comb := make([]tape.Step, len(base_pfx) + len(opfx), scratch) or_return
				copy(comb[:len(base_pfx)], base_pfx)
				copy(comb[len(base_pfx):], opfx)
				t0_prefix = comb
				has_t0_prefix = true
			}
		}
	} else if stmt.from.source == .Subquery {
		collect_static_stmt(prog, out, stmt.from.subquery, scratch, depth + 1) or_return
	} else if stmt.from.source == .Unnest {
		collect_static_expr(prog, out, stmt, stmt.from.unnest_expr, true, nil, "", scratch, depth + 1) or_return
	}

	for j in stmt.joins {
		if j.table.source == .Unnest {
			collect_static_expr(prog, out, stmt, j.table.unnest_expr, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		} else if j.table.source == .Subquery {
			collect_static_stmt(prog, out, j.table.subquery, scratch, depth + 1) or_return
		}
		collect_static_expr(prog, out, stmt, j.on, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	}
	for item in stmt.items {
		if item.kind == .Expr {
			collect_static_expr(prog, out, stmt, item.expr, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		}
	}
	collect_static_expr(prog, out, stmt, stmt.where_expr, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	for ge in stmt.group_by {
		collect_static_expr(prog, out, stmt, ge, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	}
	collect_static_expr(prog, out, stmt, stmt.having, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	for oi in stmt.order_by {
		if oi.ordinal == 0 {
			collect_static_expr(prog, out, stmt, oi.expr, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		}
	}
	return nil
}

@(private = "file")
strip_wrap_col :: proc "contextless" (steps: []tape.Step, wrap_col: string) -> []tape.Step {
	if wrap_col == "" || len(steps) == 0 {
		return steps
	}
	if nm, is_nm := steps[0].(tape.Name); is_nm && ascii_eq_fold(string(nm), wrap_col) {
		return steps[1:]
	}
	return steps
}

@(private = "file")
collect_static_expr :: proc(
	prog: ^Program,
	out: ^[dynamic]query.Demand_Path,
	stmt: ^Select_Stmt,
	e: ^Expr,
	has_t0_prefix: bool,
	t0_prefix: []tape.Step,
	t0_wrap_col: string,
	scratch: runtime.Allocator,
	depth: int,
) -> runtime.Allocator_Error {
	if e == nil || len(out^) >= MAX_PLAN_RAW_PATHS || depth > DEFAULT_MAX_DEPTH {
		return nil
	}
	switch e.kind {
	case .Literal, .Param:
	case .Path:
		if e.alias_ref >= 0 || len(e.steps) == 0 || e.whole_row || e.is_outer {
			return nil
		}
		if e.table_idx == 0 && has_t0_prefix {
			eff := strip_wrap_col(e.steps, t0_wrap_col)
			if len(eff) == 0 {
				return nil
			}
			steps := make([]tape.Step, len(t0_prefix) + len(eff), scratch) or_return
			copy(steps[:len(t0_prefix)], t0_prefix)
			copy(steps[len(t0_prefix):], eff)
			append(out, query.Demand_Path{steps = steps, grain = .Whole}) or_return
		}
	case .Unary, .Is_Null, .Is_Bool, .Cast:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	case .Binary, .Like:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	case .Between:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		collect_static_expr(prog, out, stmt, e.c, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	case .In_List:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		for item in e.list {
			collect_static_expr(prog, out, stmt, item, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		}
	case .Case:
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		for w in e.whens {
			collect_static_expr(prog, out, stmt, w.cond, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
			collect_static_expr(prog, out, stmt, w.then, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		}
		collect_static_expr(prog, out, stmt, e.b, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	case .Call:
		for arg in e.list {
			collect_static_expr(prog, out, stmt, arg, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
		}
	case .Embed, .Array_Embed, .Exists_Embed:
		if e.embed_idx >= 0 && e.embed_idx < len(prog.embeds) {
			ep := &prog.embeds[e.embed_idx]
			if ep.provider.static_paths != nil && has_t0_prefix {
				base: []tape.Step
				ok_base := false
				if e.a == nil {
					base = t0_prefix
					ok_base = true
				} else if e.a.kind == .Path && e.a.alias_ref < 0 && !e.a.is_outer && e.a.table_idx == 0 {
					if e.a.whole_row {
						base = t0_prefix
						ok_base = true
					} else if is_static_path_expr(e.a) {
						eff := strip_wrap_col(e.a.steps, t0_wrap_col)
						comb := make([]tape.Step, len(t0_prefix) + len(eff), scratch) or_return
						copy(comb[:len(t0_prefix)], t0_prefix)
						copy(comb[len(t0_prefix):], eff)
						base = comb
						ok_base = true
					}
				}
				if ok_base {
					ep_paths := ep.provider.static_paths(ep.provider.ctx, ep.handle, scratch) or_return
					for ep_p in ep_paths {
						if len(ep_p.steps) == 0 { continue }
						comb := make([]tape.Step, len(base) + len(ep_p.steps), scratch) or_return
						copy(comb[:len(base)], base)
						copy(comb[len(base):], ep_p.steps)
						append(out, query.Demand_Path{steps = comb, grain = .Whole}) or_return
					}
					return nil
				}
			}
		}
		collect_static_expr(prog, out, stmt, e.a, has_t0_prefix, t0_prefix, t0_wrap_col, scratch, depth + 1) or_return
	}
	return nil
}

// Helper for `sql.embed_provider().compose_plan`: builds a demand-narrowed plan for `prog` when
// outer `out_need` only consumes a subset of `SELECT` output columns (or `.Whole` when unbounded).
@(private)
compose_sql_plan :: proc(prog: ^Program, out_need: query.Source_Demand, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	if prog == nil || prog.stmt == nil {
		return {}, false
	}
	_ = out_need
	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	plan = query.Plan{allocator = allocator}
	plan_ok := false
	defer if !plan_ok {
		query.destroy_plan(&plan)
	}

	if prog.plan.main.mode == .Whole || prog.doc_plan.main.mode == .Whole {
		plan.main = query.whole_demand(prog.plan.main.facts || prog.doc_plan.main.facts, .Identity)
	} else if prog.plan.main.mode == .None && prog.doc_plan.main.mode == .None {
		plan.main = {mode = .None, allocator = allocator}
	} else {
		union_paths := make([dynamic]query.Demand_Path, 0, len(prog.plan.main.paths) + len(prog.doc_plan.main.paths), scratch)
		if prog.plan.main.mode == .Partial {
			for p in prog.plan.main.paths {
				_, _ = append(&union_paths, p)
			}
		}
		if prog.doc_plan.main.mode == .Partial {
			for p in prog.doc_plan.main.paths {
				_, _ = append(&union_paths, p)
			}
		}
		plan.main = query.finalize_source_demand(union_paths[:], prog.plan.main.facts || prog.doc_plan.main.facts, allocator)
	}

	if len(prog.plan.aux) > 0 {
		entries, aerr := make([]query.Named_Demand, len(prog.plan.aux), scratch)
		if aerr != nil { return {}, false }
		for &au, i in prog.plan.aux {
			entries[i] = {name = au.name, demand = query.clone_source_demand(au.demand, allocator), is_uri = au.is_uri}
		}
		if query.set_aux_demands(&plan, entries) != nil {
			for &e in entries { query.destroy_source_demand(&e.demand) }
			return {}, false
		}
	}
	if len(prog.plan.serial_why) > 0 {
		sw, serr := make([]string, len(prog.plan.serial_why), allocator)
		if serr != nil { return {}, false }
		copy(sw, prog.plan.serial_why)
		plan.serial_why = sw
	}
	if len(prog.plan.embeds) > 0 {
		ems, eerr := query.clone_embed_summaries(prog.plan.embeds, allocator)
		if eerr != nil { return {}, false }
		plan.embeds = ems
	}

	plan_ok = true
	return plan, true
}
