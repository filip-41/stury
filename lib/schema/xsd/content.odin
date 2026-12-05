package xsd

import "base:intrinsics"
import "core:slice"
import "stury:lib/schema/rules"

@(private)
Particle_Kind :: enum u8 {
	Elem,
	Seq,
	Choice,
	All,
	Any,
}

@(private)
Compiled_Particle :: struct {
	name:     string,
	children: []Compiled_Particle,
	min_occ:  u64,
	max_occ:  u64,
	offset:   u64, // DTD source offset for unresolved child diagnostics
	node:     rules.Node_Index,
	kind:     Particle_Kind,
}

@(private = "file")
Member_Range :: struct {
	name:         string,
	extra_nodes:  [dynamic]rules.Node_Index, // allocated only on duplicate distinct nodes
	min_occ:      u64,
	max_occ:      u64,
	supply_count: int,
	first_node:   rules.Node_Index,
}

@(private = "file")
Particle_Summary :: struct {
	members:      [dynamic]Member_Range,
	index:        map[string]int,
	has_wildcard: bool,
	can_empty:    bool,
}

@(private = "file")
Choice_Stats :: struct {
	min_occ: u64,
	max_occ: u64,
	seen:    int,
}

@(private)
sat_mul :: proc "contextless" (a, b: u64) -> u64 {
	if a == 0 || b == 0 { return 0 }
	if a == UNBOUNDED || b == UNBOUNDED || a > UNBOUNDED / b { return UNBOUNDED }
	return a * b
}

@(private = "file")
sat_add :: proc "contextless" (a, b: u64) -> u64 {
	if a == UNBOUNDED || b == UNBOUNDED || a > UNBOUNDED - b { return UNBOUNDED }
	return a + b
}

@(private = "file")
mr_add_node :: proc(b: ^Desc_Builder, m: ^Member_Range, nid: rules.Node_Index) {
	if m.first_node == rules.NONE { m.first_node = nid; return }
	if m.first_node == nid { return }
	for existing in m.extra_nodes {
		if existing == nid { return }
	}
	if m.extra_nodes.allocator.procedure == nil {
		m.extra_nodes = make([dynamic]rules.Node_Index, 0, 2, b.scratch)
	}
	_ = db_push(b, &m.extra_nodes, nid)
}

@(private = "file")
mr_merge_nodes :: proc(b: ^Desc_Builder, dst, src: ^Member_Range) {
	if src.first_node != rules.NONE { mr_add_node(b, dst, src.first_node) }
	for nid in src.extra_nodes { mr_add_node(b, dst, nid) }
}

@(private = "file")
mr_combine_node :: proc(b: ^Desc_Builder, m: ^Member_Range) -> rules.Node_Index {
	if m.first_node == rules.NONE { return db_singleton(b, .Any) }
	if len(m.extra_nodes) == 0 { return m.first_node }
	ao, err := make([]rules.Node_Index, 1 + len(m.extra_nodes), b.allocator)
	if err != nil { db_note_alloc_fail(b); return rules.NONE }
	ao[0] = m.first_node
	copy(ao[1:], m.extra_nodes[:])
	return db_scalar(b, rules.Node{kinds = rules.EVERY_KIND, any_of = ao})
}

@(private = "file")
ps_init :: proc(b: ^Desc_Builder, cap_hint := 4) -> Particle_Summary {
	return {
		members = make([dynamic]Member_Range, 0, cap_hint, b.scratch),
		index   = make(map[string]int, max(cap_hint, 4), b.scratch),
	}
}

@(private = "file")
ps_get_or_add :: proc(b: ^Desc_Builder, ps: ^Particle_Summary, name: string) -> (^Member_Range, int, bool) {
	if idx, ok := ps.index[name]; ok {
		return &ps.members[idx], idx, true
	}
	new_idx := len(ps.members)
	if !db_push(b, &ps.members, Member_Range{name = name, first_node = rules.NONE}) {
		return nil, -1, false
	}
	if _, merr := map_insert(&ps.index, name, new_idx); merr != nil {
		db_note_alloc_fail(b)
		return nil, -1, false
	}
	return &ps.members[new_idx], new_idx, false
}

// Compositional summary of element occurrence bounds, node types, supply counts, wildcards, and emptyability.
// Flattens nested exclusive choices and aggregates choice bounds in O(total_branch_members).
@(private = "file")
summarize_particle :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	override_occ: bool,
	depth: int,
) -> (
	res: Particle_Summary,
) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return {} }
	p_min := u64(1) if override_occ else p.min_occ
	p_max := u64(1) if override_occ else p.max_occ

	switch p.kind {
	case .Any:
		res = ps_init(b, 0)
		res.has_wildcard = p_max > 0
		res.can_empty = p_min == 0 || p_max == 0
		return res

	case .Elem:
		res = ps_init(b, 1)
		m, _, _ := ps_get_or_add(b, &res, p.name)
		if m == nil { return {} }
		m.first_node, m.min_occ, m.max_occ, m.supply_count = p.node, p_min, p_max, 1
		res.can_empty = p_min == 0 || p_max == 0
		return res

	case .Seq, .All:
		res = ps_init(b, len(p.children))
		all_empty := true
		for i in 0 ..< len(p.children) {
			ch := &p.children[i]
			if ch.kind == .Elem {
				if ch.min_occ > 0 && ch.max_occ > 0 { all_empty = false }
				m, _, existed := ps_get_or_add(b, &res, ch.name)
				if m == nil { return {} }
				mr_add_node(b, m, ch.node)
				if existed {
					m.min_occ = sat_add(m.min_occ, ch.min_occ)
					m.max_occ = sat_add(m.max_occ, ch.max_occ)
					m.supply_count += 1
				} else {
					m.min_occ, m.max_occ, m.supply_count = ch.min_occ, ch.max_occ, 1
				}
				continue
			}
			if ch.kind == .Any {
				if ch.min_occ > 0 && ch.max_occ > 0 { all_empty = false }
				if ch.max_occ > 0 && p_max > 0 { res.has_wildcard = true }
				continue
			}
			sub := summarize_particle(b, ch, false, depth + 1)
			if db_failed(b) { return {} }
			if !sub.can_empty { all_empty = false }
			if sub.has_wildcard && p_max > 0 { res.has_wildcard = true }
			for &sm in sub.members {
				m, _, existed := ps_get_or_add(b, &res, sm.name)
				if m == nil { return {} }
				mr_merge_nodes(b, m, &sm)
				if existed {
					m.min_occ = sat_add(m.min_occ, sm.min_occ)
					m.max_occ = sat_add(m.max_occ, sm.max_occ)
					m.supply_count += sm.supply_count
				} else {
					m.min_occ, m.max_occ, m.supply_count = sm.min_occ, sm.max_occ, sm.supply_count
				}
			}
		}
		for &m in res.members {
			m.min_occ = sat_mul(p_min, m.min_occ)
			m.max_occ = sat_mul(p_max, m.max_occ)
		}
		res.can_empty = p_min == 0 || p_max == 0 || all_empty
		return res

	case .Choice:
		if len(p.children) == 0 {
			res = ps_init(b, 0)
			res.can_empty = true
			return res
		}
		flat := make([dynamic]^Compiled_Particle, 0, len(p.children), b.scratch)
		any_empty := false
		flatten_choice_branches(b, p, &flat, &any_empty, depth + 1)
		if db_failed(b) { return {} }
		res = ps_init(b, len(flat))
		aggs := make([dynamic]Choice_Stats, 0, len(flat), b.scratch)

		record_branch_member :: proc(
			b: ^Desc_Builder,
			res: ^Particle_Summary,
			aggs: ^[dynamic]Choice_Stats,
			name: string,
			min_o, max_o: u64,
			single_node: rules.Node_Index,
			merge_from: ^Member_Range,
		) -> bool {
			m, idx, existed := ps_get_or_add(b, res, name)
			if m == nil { return false }
			if merge_from != nil { mr_merge_nodes(b, m, merge_from) } else { mr_add_node(b, m, single_node) }
			if !existed {
				return db_push(b, aggs, Choice_Stats{min_occ = min_o, max_occ = max_o, seen = 1})
			}
			a := &aggs^[idx]
			a.seen += 1
			a.min_occ = min(a.min_occ, min_o)
			a.max_occ = max(a.max_occ, max_o)
			return true
		}

		for br in flat {
			if br.kind == .Elem {
				if br.min_occ == 0 || br.max_occ == 0 { any_empty = true }
				if !record_branch_member(b, &res, &aggs, br.name, br.min_occ, br.max_occ, br.node, nil) { return {} }
				continue
			}
			if br.kind == .Any {
				if br.min_occ == 0 || br.max_occ == 0 { any_empty = true }
				if br.max_occ > 0 && p_max > 0 { res.has_wildcard = true }
				continue
			}
			sub := summarize_particle(b, br, false, depth + 1)
			if db_failed(b) { return {} }
			if sub.can_empty { any_empty = true }
			if sub.has_wildcard && p_max > 0 { res.has_wildcard = true }
			for &sm in sub.members {
				if !record_branch_member(b, &res, &aggs, sm.name, sm.min_occ, sm.max_occ, rules.NONE, &sm) { return {} }
			}
		}
		num_branches := len(flat)
		for &m, i in res.members {
			a := aggs[i]
			br_min := a.min_occ if (a.seen == num_branches && !any_empty) else 0
			m.min_occ = sat_mul(p_min, br_min)
			m.max_occ = sat_mul(p_max, a.max_occ)
			m.supply_count = 1
		}
		res.can_empty = p_min == 0 || p_max == 0 || any_empty
		return res
	}
	return {}
}

// Compiles a `Compiled_Particle` tree (plus optional mixed/attribute members) into a `rules.Object` node
// and any needed `all_of` choice / optional-sequence constraints.
@(private)
build_content_object :: proc(
	b: ^Desc_Builder,
	root_particle: ^Compiled_Particle,
	mixed, nillable: bool,
	extra_members: []rules.Member,
	has_wildcard_in: bool,
	title, doc_text: string,
	target_idx: rules.Node_Index = rules.NONE,
	attr_mode: Attribute_Mode = .Xml_Facts,
) -> rules.Node_Index {
	if db_failed(b) { return rules.NONE }
	sum: Particle_Summary
	if root_particle != nil {
		sum = summarize_particle(b, root_particle, false, 0)
		if db_failed(b) { return rules.NONE }
	} else {
		sum = ps_init(b, 0)
		sum.can_empty = true
	}
	has_wildcard := has_wildcard_in || sum.has_wildcard

	members_dyn := make([dynamic]rules.Member, 0, len(sum.members) + (1 if mixed else 0) + len(extra_members), b.scratch)
	outer_elem_nodes, eerr := make([]rules.Node_Index, len(sum.members), b.scratch)
	if eerr != nil { db_note_alloc_fail(b); return rules.NONE }

	for &cm, i in sum.members {
		if db_failed(b) { return rules.NONE }
		final_node: rules.Node_Index
		if cm.max_occ == 0 {
			final_node = db_singleton(b, .False)
			outer_elem_nodes[i] = final_node
		} else {
			elem_node := mr_combine_node(b, &cm)
			if db_failed(b) { return rules.NONE }
			outer_elem_nodes[i] = elem_node
			final_node = db_wrap_array(b, elem_node, cm.min_occ, cm.max_occ) if cm.max_occ > 1 else elem_node
		}
		if db_failed(b) { return rules.NONE }
		if !db_push(b, &members_dyn, rules.Member{
			name     = db_keep(b, cm.name),
			node     = final_node,
			required = cm.max_occ > 0 && cm.min_occ >= 1,
		}) {
			return rules.NONE
		}
	}

	if mixed && "#text" not_in sum.index {
		tn := db_mixed_text_node(b)
		if db_failed(b) || !db_push(b, &members_dyn, rules.Member{name = db_keep(b, "#text"), node = tn}) {
			return rules.NONE
		}
	}

	has_req_extra := false
	for em in extra_members {
		if em.required { has_req_extra = true }
		if em.name in sum.index {
			if attr_mode == .Flat_Members && em.required {
				if b.err.kind == .None {
					b.err = make_error(.Unsupported, "required attribute collides with child element under Flat_Members mode", b.err_alloc, name = em.name)
				}
				return rules.NONE
			}
			continue
		}
		if !db_push(b, &members_dyn, em) { return rules.NONE }
	}

	// Determine allowed JSON/XML kinds BEFORE compiling `all_of` constraints so constraints allow
	// `.Null` / `.String` pass-through whenever the outer object permits them (never bypassing required attrs).
	kinds := rules.Kinds{.Object}
	if mixed && !has_req_extra { kinds += {.String} }
	if (sum.can_empty && !has_req_extra) || nillable { kinds += {.Null} }
	non_obj_kinds := kinds - {.Object}

	all_of_dyn := make([dynamic]rules.Node_Index, b.scratch)
	if root_particle != nil {
		only_particles := !mixed && !has_wildcard && len(extra_members) == 0
		collect_constraints(b, root_particle, 1, 1, &sum, outer_elem_nodes, non_obj_kinds, only_particles, &all_of_dyn, 0)
		if db_failed(b) { return rules.NONE }
	}

	members_out: []rules.Member
	if len(members_dyn) > 0 {
		m_sl, merr := slice.clone(members_dyn[:], b.allocator)
		if merr != nil { db_note_alloc_fail(b); return rules.NONE }
		members_out = m_sl
	}

	add_node := rules.NONE if has_wildcard else db_singleton(b, .False)
	if db_failed(b) { delete(members_out, b.allocator); return rules.NONE }
	obj_idx := db_add_object(b, rules.Object{members = members_out, additional = add_node, keys = rules.NONE})
	if db_failed(b) { return rules.NONE }

	if root_particle != nil && particle_has_order_constraint(root_particle, 0) {
		db_record_content_model(b, obj_idx, root_particle, mixed)
		if db_failed(b) { return rules.NONE }
	}

	all_of_out: []rules.Node_Index
	if len(all_of_dyn) > 0 {
		ao_sl, aerr := slice.clone(all_of_dyn[:], b.allocator)
		if aerr != nil { db_note_alloc_fail(b); return rules.NONE }
		all_of_out = ao_sl
	}

	node := rules.Node{
		kinds = kinds, array = -1, object = obj_idx, all_of = all_of_out,
		title = db_keep(b, title), description = db_keep(b, doc_text),
	}
	if db_failed(b) { delete(all_of_out, b.allocator); return rules.NONE }
	if target_idx != rules.NONE {
		b.d.nodes[target_idx] = node
		return target_idx
	}
	return db_add_node(b, node)
}

@(private = "file")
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

@(private = "file")
make_item_count_node :: proc(b: ^Desc_Builder, min_items: u64, max_items: Maybe(u64)) -> rules.Node_Index {
	if max_items == nil && min_items == 1 { return db_singleton(b, .Non_Empty_Array) }
	return db_scalar(b, rules.Node{kinds = {.Array}, rules = {min_items = min_items, max_items = max_items}})
}

// Appends a required member into a choice/optional-sequence arm (checking item counts when the outer member is an array).
@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
collect_constraints :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	outer_min, outer_max: u64,
	outer: ^Particle_Summary,
	outer_elem_nodes: []rules.Node_Index,
	non_obj_kinds: rules.Kinds,
	only_particles: bool,
	out_all_of: ^[dynamic]rules.Node_Index,
	depth: int,
) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return }
	eff_min := sat_mul(outer_min, p.min_occ)
	eff_max := sat_mul(outer_max, p.max_occ)
	if eff_max == 0 { return }

	switch p.kind {
	case .Elem, .Any:
		return

	case .Seq, .All:
		// Optional sequence `(a, b)?`, `(a, b?)?`, `((a|b), (c|d))?`, or `(a, (a, b)?)`:
		// enforce all-or-nothing presence via `any_of([present_arm, absent_arm])`.
		if eff_min == 0 && eff_max == 1 && len(p.children) >= 1 {
			seq_sum := summarize_particle(b, p, true, depth + 1)
			if db_failed(b) { return }
			inner_ao := make([dynamic]rules.Node_Index, b.scratch)
			for i in 0 ..< len(p.children) {
				collect_constraints(b, &p.children[i], 1, 1, outer, outer_elem_nodes, {}, false, &inner_ao, depth + 1)
				if db_failed(b) { return }
			}
			req_count := 0
			group_only := make([dynamic]string, b.scratch)
			has_shared_cap := false
			for &sm in seq_sum.members {
				if sm.min_occ >= 1 { req_count += 1 }
				if oidx, ok := outer.index[sm.name]; ok {
					om := &outer.members[oidx]
					if om.supply_count == 1 {
						_ = db_push(b, &group_only, sm.name)
					} else if om.max_occ > 1 && om.max_occ != UNBOUNDED && sm.max_occ != UNBOUNDED && om.max_occ > sm.max_occ {
						has_shared_cap = true
					}
				}
			}
			need_group_guard := (req_count >= 2) || (len(inner_ao) >= 1) || (req_count >= 1 && (len(seq_sum.members) >= 2 || has_shared_cap))
			if need_group_guard && (len(group_only) > 0 || has_shared_cap) {
				any_n, false_n := db_singleton(b, .Any), db_singleton(b, .False)
				if db_failed(b) { return }
				present_m := make([dynamic]rules.Member, 0, req_count, b.scratch)
				for &sm in seq_sum.members {
					if sm.min_occ < 1 { continue }
					oidx, ok := outer.index[sm.name]
					if !ok { continue }
					om := &outer.members[oidx]
					if !push_arm_required(b, &present_m, sm.name, om, sat_add(om.min_occ, sm.min_occ), nil, any_n) { return }
				}
				absent_m := make([dynamic]rules.Member, 0, len(group_only) + 2, b.scratch)
				if !push_false_members(b, &absent_m, group_only[:], nil, false_n) { return }
				for &sm in seq_sum.members {
					oidx, ok := outer.index[sm.name]
					if !ok { continue }
					om := &outer.members[oidx]
					if om.supply_count > 1 && om.max_occ > 1 && om.max_occ != UNBOUNDED && sm.max_occ != UNBOUNDED && om.max_occ > sm.max_occ {
						if !db_push(b, &absent_m, rules.Member{name = db_keep(b, sm.name), node = make_item_count_node(b, 0, om.max_occ - sm.max_occ)}) {
							return
						}
					}
				}
				arms := make([dynamic]rules.Node_Index, 0, 3, b.scratch)
				if !db_push(b, &arms, build_arm_node(b, present_m[:], inner_ao[:])) { return }
				if !db_push(b, &arms, build_arm_node(b, absent_m[:], nil)) { return }
				if cn := finish_branch_constraint(b, &arms, false, non_obj_kinds); cn != rules.NONE {
					_ = db_push(b, out_all_of, cn)
				}
				return
			}
		}
		for i in 0 ..< len(p.children) {
			collect_constraints(b, &p.children[i], eff_min, eff_max, outer, outer_elem_nodes, non_obj_kinds, only_particles && len(p.children) == 1, out_all_of, depth + 1)
			if db_failed(b) { return }
		}

	case .Choice:
		if len(p.children) == 0 { return }
		flat := make([dynamic]^Compiled_Particle, 0, len(p.children), b.scratch)
		any_flat_empty := false
		flatten_choice_branches(b, p, &flat, &any_flat_empty, depth + 1)
		if db_failed(b) { return }
		if len(flat) == 1 {
			collect_constraints(b, flat[0], eff_min, eff_max, outer, outer_elem_nodes, non_obj_kinds, only_particles, out_all_of, depth + 1)
			return
		}
		if cn := compile_choice_node(b, flat[:], eff_min, eff_max, any_flat_empty, outer, outer_elem_nodes, non_obj_kinds, only_particles, depth + 1); cn != rules.NONE {
			_ = db_push(b, out_all_of, cn)
		}
	}
}

@(private = "file")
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

	// Fast O(N) path for disjoint single-scalar `.Elem` choices (all required, all optional `(a0?)|(a1?)|...`, or mixed),
	// bypassing per-branch `Particle_Summary` map allocations completely.
	if eff_max == 1 {
		seen, serr := make([]bool, len(outer.members), b.scratch)
		if serr != nil { db_note_alloc_fail(b); return rules.NONE }
		all_single_scalar := true
		any_opt := eff_min == 0 || any_flat_empty
		for br in branches {
			if br.kind != .Elem || br.max_occ != 1 { all_single_scalar = false; break }
			oidx, ok := outer.index[br.name]
			if !ok || seen[oidx] || outer.members[oidx].supply_count != 1 || outer.members[oidx].max_occ != 1 ||
				(br.node != rules.NONE && br.node != outer_elem_nodes[oidx]) {
				all_single_scalar = false
				break
			}
			seen[oidx] = true
			if br.min_occ == 0 { any_opt = true }
		}
		if all_single_scalar {
			arms := make([dynamic]rules.Node_Index, 0, len(branches) + 2, b.scratch)
			for br in branches {
				m := [1]rules.Member{{name = db_keep(b, br.name), node = any_n, required = true, only_required = true}}
				if !db_push(b, &arms, build_arm_node(b, m[:], nil)) { return rules.NONE }
			}
			if any_opt {
				if only_particles && len(branches) == len(outer.members) {
					if !db_push(b, &arms, db_scalar(b, rules.Node{kinds = {.Object}, rules = {max_members = 0}})) { return rules.NONE }
				} else {
					empty_m := make([dynamic]rules.Member, 0, len(branches), b.scratch)
					for br in branches {
						if !db_push(b, &empty_m, rules.Member{name = db_keep(b, br.name), node = false_n}) { return rules.NONE }
					}
					if !db_push(b, &arms, build_arm_node(b, empty_m[:], nil)) { return rules.NONE }
				}
			}
			return finish_branch_constraint(b, &arms, true, non_obj_kinds)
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
			st, existed := stats[sm.name]
			if existed {
				has_branch_overlap = true
				st.seen += 1
				st.min_occ = min(st.min_occ, sm.min_occ)
				st.max_occ = max(st.max_occ, sm.max_occ)
			} else {
				st = {min_occ = sm.min_occ, max_occ = sm.max_occ, seen = 1}
				if oidx, ok := outer.index[sm.name]; ok {
					if outer.members[oidx].supply_count > 1 {
						has_shared_external = true
						if !db_push(b, &shared_ext_names, sm.name) { return rules.NONE }
					} else {
						if !db_push(b, &choice_only, sm.name) { return rules.NONE }
					}
				}
			}
			if _, merr := map_insert(&stats, sm.name, st); merr != nil { db_note_alloc_fail(b); return rules.NONE }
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

// ============================================================================
// Ordered XML Content Models (64-state Glushkov NFA + O(N) Linear Sequence)
// ============================================================================

@(private = "file")
MAX_GLUSHKOV_STATES :: 64

@(private = "file")
Glushkov_Frag :: struct {
	first:    u64,
	last:     u64,
	nullable: bool,
}

@(private = "file")
Glushkov_Status :: enum u8 {
	Ok,
	Overflow,
	Unsupported_All,
	Failed,
}

@(private = "file")
particle_has_order_constraint :: proc(p: ^Compiled_Particle, depth: int) -> bool {
	if p == nil || p.max_occ == 0 || depth > 128 { return false }
	switch p.kind {
	case .Elem, .Any, .All:
		return false
	case .Choice:
		if (p.max_occ > 1 && p.max_occ != UNBOUNDED) || p.min_occ > 1 { return true }
		for i in 0 ..< len(p.children) {
			if particle_has_order_constraint(&p.children[i], depth + 1) { return true }
		}
		return false
	case .Seq:
		active := 0
		for i in 0 ..< len(p.children) {
			ch := &p.children[i]
			if ch.max_occ == 0 { continue }
			active += 1
			if active >= 2 { return true }
			if particle_has_order_constraint(ch, depth + 1) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
particle_has_active :: proc(p: ^Compiled_Particle, depth: int) -> bool {
	if p == nil || p.max_occ == 0 || depth > 128 { return false }
	switch p.kind {
	case .Elem, .Any:
		return true
	case .Seq, .Choice, .All:
		for i in 0 ..< len(p.children) {
			if particle_has_active(&p.children[i], depth + 1) { return true }
		}
		return false
	}
	return false
}

@(private = "file")
glushkov_add_follow :: proc "contextless" (particles: []rules.Xml_Particle, from_mask, to_mask: u64) {
	if from_mask == 0 || to_mask == 0 { return }
	for m := from_mask; m != 0; m &= m - 1 {
		idx := intrinsics.count_trailing_zeros(m)
		particles[idx].follow_mask |= to_mask
	}
}

@(private = "file")
glushkov_concat :: proc "contextless" (particles: []rules.Xml_Particle, a, b: Glushkov_Frag) -> Glushkov_Frag {
	glushkov_add_follow(particles, a.last, b.first)
	return {
		first    = a.first | (b.first if a.nullable else 0),
		last     = b.last | (a.last if b.nullable else 0),
		nullable = a.nullable && b.nullable,
	}
}

@(private = "file")
glushkov_build_inner :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	particles: ^[dynamic]rules.Xml_Particle,
	depth: int,
) -> (Glushkov_Frag, Glushkov_Status) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return {}, .Failed }
	switch p.kind {
	case .Elem:
		if len(particles^) >= MAX_GLUSHKOV_STATES { return {}, .Overflow }
		idx := len(particles^)
		kept := db_keep(b, p.name)
		if db_failed(b) || !db_push(b, particles, rules.Xml_Particle{name = kept}) { return {}, .Failed }
		bit := u64(1) << uint(idx)
		return {first = bit, last = bit, nullable = false}, .Ok

	case .Any:
		if len(particles^) >= MAX_GLUSHKOV_STATES { return {}, .Overflow }
		idx := len(particles^)
		if !db_push(b, particles, rules.Xml_Particle{is_any = true}) { return {}, .Failed }
		bit := u64(1) << uint(idx)
		return {first = bit, last = bit, nullable = false}, .Ok

	case .Seq:
		if len(p.children) == 0 { return {nullable = true}, .Ok }
		acc := Glushkov_Frag{nullable = true}
		for i in 0 ..< len(p.children) {
			sub, st := glushkov_build_particle(b, &p.children[i], particles, depth + 1)
			if st != .Ok { return {}, st }
			acc = glushkov_concat(particles^[:], acc, sub)
		}
		return acc, .Ok

	case .Choice:
		if len(p.children) == 0 { return {nullable = true}, .Ok }
		acc: Glushkov_Frag
		for i in 0 ..< len(p.children) {
			sub, st := glushkov_build_particle(b, &p.children[i], particles, depth + 1)
			if st != .Ok { return {}, st }
			acc.first |= sub.first
			acc.last |= sub.last
			acc.nullable ||= sub.nullable
		}
		return acc, .Ok

	case .All:
		return {}, .Unsupported_All
	}
	return {nullable = true}, .Ok
}

@(private = "file")
glushkov_build_particle :: proc(
	b: ^Desc_Builder,
	p: ^Compiled_Particle,
	particles: ^[dynamic]rules.Xml_Particle,
	depth: int,
) -> (Glushkov_Frag, Glushkov_Status) {
	if !db_check_depth(b, depth) || !db_charge_step(b) { return {}, .Failed }
	if p.max_occ == 0 || !particle_has_active(p, 0) {
		return {nullable = true}, .Ok
	}
	// Fast paths for common occurrences (`{1,1}`, `{0,1}`, `{1,inf}`, `{0,inf}`).
	if p.max_occ == 1 {
		f, st := glushkov_build_inner(b, p, particles, depth + 1)
		if st != .Ok { return {}, st }
		if p.min_occ == 0 { f.nullable = true }
		return f, .Ok
	}
	if p.max_occ == UNBOUNDED {
		if p.min_occ <= 1 {
			f, st := glushkov_build_inner(b, p, particles, depth + 1)
			if st != .Ok { return {}, st }
			glushkov_add_follow(particles^[:], f.last, f.first)
			if p.min_occ == 0 { f.nullable = true }
			return f, .Ok
		}
		if p.min_occ > MAX_GLUSHKOV_STATES { return {}, .Overflow }
		acc := Glushkov_Frag{nullable = true}
		for _ in 0 ..< p.min_occ - 1 {
			sub, st := glushkov_build_inner(b, p, particles, depth + 1)
			if st != .Ok { return {}, st }
			acc = glushkov_concat(particles^[:], acc, sub)
		}
		tail, st := glushkov_build_inner(b, p, particles, depth + 1)
		if st != .Ok { return {}, st }
		glushkov_add_follow(particles^[:], tail.last, tail.first)
		return glushkov_concat(particles^[:], acc, tail), .Ok
	}
	// Finite bounded repetition `E{min_occ, max_occ}`: `min_occ` required copies + nested optional suffix `(E (E ...)?)?`.
	if p.max_occ > MAX_GLUSHKOV_STATES { return {}, .Overflow }
	acc := Glushkov_Frag{nullable = true}
	for _ in 0 ..< p.min_occ {
		sub, st := glushkov_build_inner(b, p, particles, depth + 1)
		if st != .Ok { return {}, st }
		acc = glushkov_concat(particles^[:], acc, sub)
	}
	opt_n := p.max_occ - p.min_occ
	if opt_n > 0 {
		opt_frags := make([dynamic]Glushkov_Frag, 0, int(opt_n), b.scratch)
		for _ in 0 ..< opt_n {
			sub, st := glushkov_build_inner(b, p, particles, depth + 1)
			if st != .Ok { return {}, st }
			if !db_push(b, &opt_frags, sub) { return {}, .Failed }
		}
		suffix := opt_frags[len(opt_frags) - 1]
		suffix.nullable = true
		for i := len(opt_frags) - 2; i >= 0; i -= 1 {
			suffix = glushkov_concat(particles^[:], opt_frags[i], suffix)
			suffix.nullable = true
		}
		acc = glushkov_concat(particles^[:], acc, suffix)
	}
	return acc, .Ok
}

// O(N) linear sequence fallback for flat distinct-element sequences exceeding 64 Glushkov NFA states.
@(private = "file")
try_build_linear_sequence :: proc(
	b: ^Desc_Builder,
	root: ^Compiled_Particle,
	obj_idx: i32,
	mixed: bool,
) -> (cm: rules.Xml_Content_Model, ok: bool) {
	if root.kind != .Seq || root.min_occ > 1 || root.max_occ != 1 { return {}, false }
	slots := make([dynamic]rules.Xml_Particle, 0, len(root.children), b.scratch)
	seen := make(map[string]struct{}, max(len(root.children), 8), b.scratch)

	flatten_seq :: proc(
		b: ^Desc_Builder,
		p: ^Compiled_Particle,
		slots: ^[dynamic]rules.Xml_Particle,
		seen: ^map[string]struct{},
		depth: int,
	) -> bool {
		if depth > 64 || db_failed(b) { return false }
		for i in 0 ..< len(p.children) {
			ch := &p.children[i]
			if ch.max_occ == 0 { continue }
			if ch.kind == .Seq && ch.min_occ == 1 && ch.max_occ == 1 {
				if !flatten_seq(b, ch, slots, seen, depth + 1) { return false }
				continue
			}
			if ch.kind != .Elem { return false }
			if ch.name in seen^ { return false }
			if ch.min_occ >= u64(max(u32)) || (ch.max_occ != UNBOUNDED && ch.max_occ >= u64(max(u32))) { return false }
			if _, merr := map_insert(seen, ch.name, struct{}{}); merr != nil {
				db_note_alloc_fail(b)
				return false
			}
			kept := db_keep(b, ch.name)
			if db_failed(b) { return false }
			max_u := max(u32) if ch.max_occ == UNBOUNDED else u32(ch.max_occ)
			if !db_push(b, slots, rules.Xml_Particle{name = kept, min_occ = u32(ch.min_occ), max_occ = max_u}) {
				return false
			}
		}
		return true
	}

	if !flatten_seq(b, root, &slots, &seen, 0) || db_failed(b) || len(slots) < 2 { return {}, false }
	last_req := i32(-1)
	for &sp, idx in slots {
		sp.prev_req = last_req
		if sp.min_occ > 0 { last_req = i32(idx) }
	}
	return {
		object    = obj_idx,
		particles = slots[:],
		last_req  = last_req,
		nullable  = root.min_occ == 0 || last_req < 0,
		mixed     = mixed,
		linear    = true,
	}, true
}

@(private = "file")
db_record_content_model :: proc(b: ^Desc_Builder, obj_idx: i32, root: ^Compiled_Particle, mixed: bool) {
	if db_failed(b) { return }
	particles := make([dynamic]rules.Xml_Particle, 0, min(len(root.children) + 4, MAX_GLUSHKOV_STATES), b.scratch)
	frag, st := glushkov_build_particle(b, root, &particles, 0)
	switch st {
	case .Failed:
		return
	case .Ok:
		if len(particles) == 0 { return }
		cm := rules.Xml_Content_Model{
			object      = obj_idx,
			particles   = particles[:],
			first_mask  = frag.first,
			accept_mask = frag.last,
			nullable    = frag.nullable,
			mixed       = mixed,
		}
		_ = db_push_cm(b, cm)
	case .Overflow:
		if lin_cm, lok := try_build_linear_sequence(b, root, obj_idx, mixed); lok {
			_ = db_push_cm(b, lin_cm)
			return
		}
		if !db_failed(b) {
			b.err = make_error(.Unsupported, "ordered XML content model exceeds 64 NFA states", b.err_alloc)
		}
	case .Unsupported_All:
		if !db_failed(b) {
			b.err = make_error(.Unsupported, "xs:all inside an ordered content model is not supported", b.err_alloc)
		}
	}
}
