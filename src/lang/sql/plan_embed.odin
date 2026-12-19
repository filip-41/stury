package sql

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/query"

// Demand composition for scalar/table-valued embedded `~<lang>(...)` queries and `~sql(...)` provider plans.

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

@(private)
collect_scalar_embed_demand :: proc(ds: ^Demand_Set, tmap: ^Table_Need_Map, e: ^Expr, grain: tape.Grain, depth: int) {
	if ds.prog == nil || e.embed_idx < 0 || e.embed_idx >= len(ds.prog.embeds) {
		collect_expr_demands(ds, tmap, e.a, .Whole, depth)
		return
	}
	ep := &ds.prog.embeds[e.embed_idx]
	// For `.Exists_Embed` (`EXISTS(~...)`) or `~... IS [NOT] NULL` (`grain == .Exists`),
	// pass `Partial [{steps = nil, grain = .Exists}]` (not `.None`) so `~jq('.', payload) IS NOT NULL`
	// still demands `payload` with `.Exists` grain instead of dropping it.
	exists_path := [1]query.Demand_Path{{steps = nil, grain = .Exists}}
	out_need := query.Source_Demand{mode = .Whole, reason = .Identity}
	if e.kind == .Exists_Embed || grain == .Exists {
		out_need = {mode = .Partial, paths = exists_path[:]}
	}
	inner_plan: query.Plan
	composed := false
	if ep.provider.compose_plan != nil {
		inner_plan, composed = ep.provider.compose_plan(ep.handle, out_need, nil, ds.scratch)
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
			} else {
				ds.main.whole, ds.main.reason = true, .Whole_Op
				ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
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
		} else {
			ds.main.whole, ds.main.reason = true, .Whole_Op
			ds.main_doc.whole, ds.main_doc.reason = true, .Whole_Op
		}
		return
	}
	if tmap == nil || target_ti < 0 || target_ti >= len(tmap.slots) {
		merge_source_demand_into(ds, &ds.main, target_prefix, &inner_plan.main)
		merge_source_demand_into(ds, &ds.main_doc, target_prefix, &inner_plan.main, insert_all = true)
		return
	}
	merge_source_demand_into(ds, &tmap.slots[target_ti], target_prefix, &inner_plan.main)
}

@(private)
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
		inner_plan, composed = ep.provider.compose_plan(ep.handle, row_need, nil, ds.scratch)
	}
	defer if composed {
		query.destroy_plan(&inner_plan)
	}

	// Correlated `JOIN LATERAL ~<lang>('...', alias[.path])` feeds back into preceding slot `tbl.embed_src_table`.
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

	// Inherit `Per_Element_Split` for top-level `FROM ~jq('.items[]')` / `FROM ~jsonpath('$.orders[*]')`
	// only when there is no 1-column wrapping alias and the inner split is pure (`has_each == true`, no post-filter).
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

// Builds a demand-narrowed plan for `sql.embed_provider().compose_plan`.
// Because `Embed_Provider.run` evaluates all `SELECT` items without receiving `out_need`
// (and SQL raises `unknown column` on missing fields under `!permissive`), only `out_need.facts`
// is composed here to keep plan demands and runtime `build_select_row` accesses in sync.
@(private)
compose_sql_plan :: proc(prog: ^Program, out_need: query.Source_Demand, allocator: runtime.Allocator) -> (plan: query.Plan, ok: bool) {
	if prog == nil || prog.stmt == nil {
		return {}, false
	}
	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, allocator, allocator, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)

	plan = query.Plan{allocator = allocator}
	plan_ok := false
	defer if !plan_ok {
		query.destroy_plan(&plan)
	}

	facts := prog.plan.main.facts || prog.doc_plan.main.facts || out_need.facts
	if prog.plan.main.mode == .Whole || prog.doc_plan.main.mode == .Whole {
		reason := prog.plan.main.reason if (prog.plan.main.mode == .Whole && prog.plan.main.reason != .None) else (prog.doc_plan.main.reason if (prog.doc_plan.main.mode == .Whole && prog.doc_plan.main.reason != .None) else .Identity)
		plan.main = query.whole_demand(facts, reason)
	} else if prog.plan.main.mode == .None && prog.doc_plan.main.mode == .None {
		plan.main = {mode = .None, facts = facts, allocator = allocator}
	} else {
		n_raw := len(prog.plan.main.paths) + len(prog.doc_plan.main.paths)
		union_paths, uerr := make([dynamic]query.Demand_Path, 0, n_raw, scratch)
		if uerr != nil && n_raw > 0 {
			return {}, false
		}
		if prog.plan.main.mode == .Partial {
			for p in prog.plan.main.paths {
				if _, aerr := append(&union_paths, p); aerr != nil {
					return {}, false
				}
			}
		}
		if prog.doc_plan.main.mode == .Partial {
			for p in prog.doc_plan.main.paths {
				if _, aerr := append(&union_paths, p); aerr != nil {
					return {}, false
				}
			}
		}
		plan.main = query.finalize_source_demand(union_paths[:], facts, allocator)
		if len(union_paths) > 0 && plan.main.mode == .None {
			return {}, false
		}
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
