package xsd

import "core:slice"
import "stury:lib/schema/rules"

@(private)
flatten_choice_branches :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	out: ^[dynamic]^Compiled_Particle,
	any_empty: ^bool,
	depth: int,
) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return }
	for i in 0 ..< len(p.children) {
		ch := &p.children[i]
		if ch.kind == .Choice && ch.max_occ == 1 && ch.min_occ <= 1 {
			if ch.min_occ == 0 || len(ch.children) == 0 { any_empty^ = true }
			flatten_choice_branches(b, ch, out, any_empty, depth + 1)
			if db_failed(b) { return }
		} else {
			_ = db_push(b, out, ch)
		}
	}
}

@(private)
make_item_count_node :: proc(b: ^Desc_Builder, min_items: u64, max_items: Maybe(u64)) -> rules.Node_Index {
	if max_items == nil && min_items == 1 { return db_singleton(b, .Non_Empty_Array) }
	return db_scalar(b, rules.Node{kinds = {.Array}, rules = {min_items = min_items, max_items = max_items}})
}

// Appends a required member into a choice/optional-sequence arm (checking item counts when the outer member is an array).
@(private)
push_arm_required :: proc(
	b: ^Desc_Builder,
	dst: ^[dynamic]rules.Member,
	name: string,
	om: ^Member_Range,
	need_items: u64,
	max_items: Maybe(u64),
	any_n: rules.Node_Index,
	override_node: rules.Node_Index = rules.NONE,
) -> bool {
	m_node := any_n
	only_req := true
	if override_node != rules.NONE {
		m_node, only_req = override_node, false
	} else if om.max_occ > 1 {
		m_node, only_req = make_item_count_node(b, max(need_items, 1), max_items), false
	}
	return db_push(b, dst, rules.Member{
		name          = db_keep(b, name),
		node          = m_node,
		required      = true,
		only_required = only_req,
	})
}

@(private)
push_false_members :: proc(
	b: ^Desc_Builder,
	dst: ^[dynamic]rules.Member,
	names: []string,
	skip: ^map[string]int,
	false_n: rules.Node_Index,
) -> bool {
	for nm in names {
		if skip != nil && nm in skip^ { continue }
		if !db_push(b, dst, rules.Member{name = db_keep(b, nm), node = false_n}) { return false }
	}
	return true
}

@(private = "file")
push_shared_caps :: proc(
	b: ^Desc_Builder,
	dst: ^[dynamic]rules.Member,
	shared_names: []string,
	skip: ^map[string]int,
	outer: ^Particle_Summary,
	stats: ^map[string]Choice_Stats,
) -> bool {
	for sh_name in shared_names {
		if skip != nil && sh_name in skip^ { continue }
		oidx, ok := outer.index[sh_name]
		if !ok { continue }
		om := &outer.members[oidx]
		cmax := stats^[sh_name].max_occ
		if om.max_occ > 1 && om.max_occ != UNBOUNDED && cmax != UNBOUNDED && om.max_occ > cmax {
			if !db_push(b, dst, rules.Member{name = db_keep(b, sh_name), node = make_item_count_node(b, 0, om.max_occ - cmax)}) {
				return false
			}
		}
	}
	return true
}

@(private)
build_arm_node :: proc(b: ^Desc_Builder, members: []rules.Member, inner_all_of: []rules.Node_Index) -> rules.Node_Index {
	arm_m: []rules.Member
	if len(members) > 0 {
		sl, merr := slice.clone(members, b.allocator)
		if merr != nil { db_note_alloc_fail(b); return rules.NONE }
		arm_m = sl
	}
	oidx := db_add_object(b, rules.Object{members = arm_m, additional = rules.NONE, keys = rules.NONE})
	if db_failed(b) { return rules.NONE }
	arm_ao: []rules.Node_Index
	if len(inner_all_of) > 0 {
		ao, aerr := slice.clone(inner_all_of, b.allocator)
		if aerr != nil { db_note_alloc_fail(b); return rules.NONE }
		arm_ao = ao
	}
	return db_add_node(b, rules.Node{kinds = {.Object}, array = -1, object = oidx, all_of = arm_ao})
}

@(private)
finish_branch_constraint :: proc(
	b: ^Desc_Builder,
	arms: ^[dynamic]rules.Node_Index,
	use_one_of: bool,
	non_obj_kinds: rules.Kinds,
) -> rules.Node_Index {
	if len(arms^) == 0 { return rules.NONE }
	if non_obj_kinds != {} {
		if !db_push(b, arms, db_scalar(b, rules.Node{kinds = non_obj_kinds})) { return rules.NONE }
	}
	arms_sl, aerr := slice.clone(arms^[:], b.allocator)
	if aerr != nil { db_note_alloc_fail(b); return rules.NONE }
	k := rules.EVERY_KIND if non_obj_kinds != {} else rules.Kinds{.Object}
	if use_one_of { return db_scalar(b, rules.Node{kinds = k, one_of = arms_sl}) }
	return db_scalar(b, rules.Node{kinds = k, any_of = arms_sl})
}

// Fast O(N) path for disjoint single-scalar `.Elem` choices (required, optional, or mixed),
// bypassing per-branch `Particle_Summary` map allocations completely.
@(private = "file")
try_compile_disjoint_scalar_choice :: proc(
	b: ^Desc_Builder,
	branches: []^Compiled_Particle,
	eff_min: u64,
	any_flat_empty: bool,
	outer: ^Particle_Summary,
	outer_elem_nodes: []rules.Node_Index,
	non_obj_kinds: rules.Kinds,
	only_particles: bool,
	any_n, false_n: rules.Node_Index,
) -> (rules.Node_Index, bool) {
	seen, serr := make([]bool, len(outer.members), b.scratch)
	if serr != nil { db_note_alloc_fail(b); return rules.NONE, true }
	any_opt := eff_min == 0 || any_flat_empty
	for br in branches {
		if br.kind != .Elem || br.max_occ != 1 { return rules.NONE, false }
		oidx, ok := outer.index[br.name]
		if !ok || seen[oidx] || outer.members[oidx].supply_count != 1 || outer.members[oidx].max_occ != 1 ||
			(br.node != rules.NONE && br.node != outer_elem_nodes[oidx]) {
			return rules.NONE, false
		}
		seen[oidx] = true
		if br.min_occ == 0 { any_opt = true }
	}
	arms := make([dynamic]rules.Node_Index, 0, len(branches) + 2, b.scratch)
	for br in branches {
		m := [1]rules.Member{{name = db_keep(b, br.name), node = any_n, required = true, only_required = true}}
		if !db_push(b, &arms, build_arm_node(b, m[:], nil)) { return rules.NONE, true }
	}
	if any_opt {
		if only_particles && len(branches) == len(outer.members) {
			if !db_push(b, &arms, db_scalar(b, rules.Node{kinds = {.Object}, rules = {max_members = 0}})) { return rules.NONE, true }
		} else {
			empty_m := make([dynamic]rules.Member, 0, len(branches), b.scratch)
			for br in branches {
				if !db_push(b, &empty_m, rules.Member{name = db_keep(b, br.name), node = false_n}) { return rules.NONE, true }
			}
			if !db_push(b, &arms, build_arm_node(b, empty_m[:], nil)) { return rules.NONE, true }
		}
	}
	return finish_branch_constraint(b, &arms, true, non_obj_kinds), true
}

@(private)
compile_choice_node :: proc(
	b: ^Desc_Builder,
	branches: []^Compiled_Particle,
	eff_min, eff_max: u64,
	any_flat_empty: bool,
	outer: ^Particle_Summary,
	outer_elem_nodes: []rules.Node_Index,
	non_obj_kinds: rules.Kinds,
	only_particles: bool,
	depth: int,
) -> rules.Node_Index {
	if db_failed(b) || len(branches) == 0 { return rules.NONE }
	any_n, false_n := db_singleton(b, .Any), db_singleton(b, .False)
	if db_failed(b) { return rules.NONE }

	if eff_max == 1 {
		if cn, handled := try_compile_disjoint_scalar_choice(b, branches, eff_min, any_flat_empty, outer, outer_elem_nodes, non_obj_kinds, only_particles, any_n, false_n); handled {
			return cn
		}
	}

	br_sums, berr := make([]Particle_Summary, len(branches), b.scratch)
	br_inner, ierr := make([][dynamic]rules.Node_Index, len(branches), b.scratch)
	if berr != nil || ierr != nil { db_note_alloc_fail(b); return rules.NONE }

	// Single stats map tracks seen count, min_occ, and max_occ across all branches in O(total_branch_members).
	stats := make(map[string]Choice_Stats, len(branches) * 2, b.scratch)
	choice_only := make([dynamic]string, 0, len(branches), b.scratch)
	shared_ext_names := make([dynamic]string, b.scratch)
	has_branch_overlap, has_shared_external := false, false
	empty_branches := 0

	for br, bi in branches {
		br_sums[bi] = summarize_particle(b, br, false, depth + 1)
		if db_failed(b) { return rules.NONE }
		br_inner[bi] = make([dynamic]rules.Node_Index, b.scratch)
		collect_constraints(b, br, 1, 1, outer, outer_elem_nodes, {}, false, &br_inner[bi], depth + 1)
		if db_failed(b) { return rules.NONE }
		if br_sums[bi].can_empty { empty_branches += 1 }
		for &sm in br_sums[bi].members {
			_, val_ptr, just_inserted, merr := map_entry(&stats, sm.name)
			if merr != nil { db_note_alloc_fail(b); return rules.NONE }
			if !just_inserted {
				has_branch_overlap = true
				val_ptr.seen += 1
				val_ptr.min_occ = min(val_ptr.min_occ, sm.min_occ)
				val_ptr.max_occ = max(val_ptr.max_occ, sm.max_occ)
			} else {
				val_ptr^ = {min_occ = sm.min_occ, max_occ = sm.max_occ, seen = 1}
				if oidx, ok := outer.index[sm.name]; ok {
					if outer.members[oidx].supply_count > 1 {
						has_shared_external = true
						if !db_push(b, &shared_ext_names, sm.name) { return rules.NONE }
					} else {
						if !db_push(b, &choice_only, sm.name) { return rules.NONE }
					}
				}
			}
		}
	}
	for _, &st in stats {
		if st.seen < len(branches) { st.min_occ = 0 }
	}

	// Repeatable choice (`eff_max > 1`): require at least one branch's required elements to be non-empty.
	if eff_max > 1 {
		if eff_min == 0 || any_flat_empty || empty_branches > 0 { return rules.NONE }
		arms := make([dynamic]rules.Node_Index, 0, len(branches) + 1, b.scratch)
		for bi in 0 ..< len(branches) {
			arm_m := make([dynamic]rules.Member, 0, len(br_sums[bi].members), b.scratch)
			for &sm in br_sums[bi].members {
				if sm.min_occ < 1 { continue }
				oidx, ok := outer.index[sm.name]
				if !ok { continue }
				if !push_arm_required(b, &arm_m, sm.name, &outer.members[oidx], sm.min_occ, nil, any_n) { return rules.NONE }
			}
			if len(arm_m) == 0 && len(br_inner[bi]) == 0 { continue }
			if !db_push(b, &arms, build_arm_node(b, arm_m[:], br_inner[bi][:])) { return rules.NONE }
		}
		return finish_branch_constraint(b, &arms, false, non_obj_kinds)
	}

	// General exclusive choice (`eff_max == 1`).
	use_one_of := !has_branch_overlap && !has_shared_external && empty_branches <= 1
	need_exclude := make([dynamic]string, b.scratch)
	br_self_excl, serr := make([]bool, len(branches), b.scratch)
	if serr != nil { db_note_alloc_fail(b); return rules.NONE }

	if use_one_of {
		need_exclude_set := make(map[string]bool, 8, b.scratch)
		for bi in 0 ..< len(branches) {
			bs := &br_sums[bi]
			req_cnt, has_custom := 0, len(br_inner[bi]) > 0
			for &sm in bs.members {
				if sm.min_occ >= 1 { req_cnt += 1 }
				if oidx, ok := outer.index[sm.name]; ok {
					om := &outer.members[oidx]
					if (sm.first_node != rules.NONE && (len(sm.extra_nodes) > 0 || sm.first_node != outer_elem_nodes[oidx])) ||
						(om.max_occ > 1 && sm.max_occ < om.max_occ) {
						has_custom = true
					}
				}
			}
			// Only single-member required branches (`len == 1`) are self-excluding under `one_of`;
			// branches with optional siblings `(a, b?)` must exclude peers so `{a, b, c}` is rejected.
			self_excl := len(bs.members) == 1 && req_cnt == 1 && !has_custom
			br_self_excl[bi] = self_excl
			if !self_excl {
				for &sm in bs.members {
					oidx, ok := outer.index[sm.name]
					if !ok || outer.members[oidx].supply_count > 1 || need_exclude_set[sm.name] { continue }
					if _, merr := map_insert(&need_exclude_set, sm.name, true); merr != nil { db_note_alloc_fail(b); return rules.NONE }
					if !db_push(b, &need_exclude, sm.name) { return rules.NONE }
				}
			}
		}
	}
	if db_failed(b) { return rules.NONE }

	arms := make([dynamic]rules.Node_Index, 0, len(branches) + 2, b.scratch)
	for bi in 0 ..< len(branches) {
		bs := &br_sums[bi]
		m_dyn := make([dynamic]rules.Member, 0, len(bs.members) + len(need_exclude), b.scratch)
		for &sm in bs.members {
			oidx, ok := outer.index[sm.name]
			if !ok { continue }
			om := &outer.members[oidx]
			// Forbidden (`maxOccurs="0"`) inside this branch: reject member if choice-only, or cap if shared.
			if sm.max_occ == 0 {
				if om.supply_count == 1 {
					if !db_push(b, &m_dyn, rules.Member{name = db_keep(b, sm.name), node = false_n}) { return rules.NONE }
				} else if om.max_occ > 1 && om.max_occ != UNBOUNDED {
					cmax := stats[sm.name].max_occ
					if cmax != UNBOUNDED && om.max_occ > cmax {
						if !db_push(b, &m_dyn, rules.Member{name = db_keep(b, sm.name), node = make_item_count_node(b, 0, om.max_occ - cmax)}) { return rules.NONE }
					}
				}
				continue
			}
			// Only emit a branch-specific item type override when `supply_count == 1` (or scalar `max_occ == 1`),
			// never overwriting mixed-type shared arrays like `(a:int, (a:str | b))`.
			ov_node := rules.NONE
			if (om.supply_count == 1 || om.max_occ == 1) && sm.first_node != rules.NONE && (len(sm.extra_nodes) > 0 || sm.first_node != outer_elem_nodes[oidx]) {
				bn := mr_combine_node(b, &sm)
				ov_node = db_wrap_array(b, bn, sm.min_occ, sm.max_occ) if om.max_occ > 1 else bn
				if db_failed(b) { return rules.NONE }
			}
			branch_max: Maybe(u64) = nil
			if om.supply_count == 1 && om.max_occ > 1 && sm.max_occ < om.max_occ {
				branch_max = sm.max_occ
			}
			if sm.min_occ >= 1 {
				out_min := om.min_occ - min(om.min_occ, stats[sm.name].min_occ)
				if !push_arm_required(b, &m_dyn, sm.name, om, sat_add(out_min, sm.min_occ), branch_max, any_n, ov_node) { return rules.NONE }
			} else if ov_node != rules.NONE {
				if !db_push(b, &m_dyn, rules.Member{name = db_keep(b, sm.name), node = ov_node}) { return rules.NONE }
			} else if branch_max != nil {
				if !db_push(b, &m_dyn, rules.Member{name = db_keep(b, sm.name), node = make_item_count_node(b, 0, branch_max)}) { return rules.NONE }
			}
		}
		excl_list := choice_only[:] if !br_self_excl[bi] else need_exclude[:]
		if !push_false_members(b, &m_dyn, excl_list, &bs.index, false_n) { return rules.NONE }
		if !push_shared_caps(b, &m_dyn, shared_ext_names[:], &bs.index, outer, &stats) { return rules.NONE }
		if db_failed(b) || !db_push(b, &arms, build_arm_node(b, m_dyn[:], br_inner[bi][:])) { return rules.NONE }
	}

	if (eff_min == 0 || any_flat_empty) && empty_branches == 0 && (len(choice_only) > 0 || len(shared_ext_names) > 0) {
		empty_m := make([dynamic]rules.Member, 0, len(choice_only) + len(shared_ext_names), b.scratch)
		if !push_false_members(b, &empty_m, choice_only[:], nil, false_n) { return rules.NONE }
		if !push_shared_caps(b, &empty_m, shared_ext_names[:], nil, outer, &stats) { return rules.NONE }
		if !db_push(b, &arms, build_arm_node(b, empty_m[:], nil)) { return rules.NONE }
	}

	return finish_branch_constraint(b, &arms, use_one_of, non_obj_kinds)
}
