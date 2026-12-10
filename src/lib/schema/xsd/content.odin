package xsd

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
	wildcard: Xsd_Wildcard,
	min_occ:  u64,
	max_occ:  u64,
	offset:   u64, // DTD source offset for unresolved child diagnostics
	node:     rules.Node_Index,
	kind:     Particle_Kind,
}

@(private)
Member_Range :: struct {
	name:         string,
	extra_nodes:  [dynamic]rules.Node_Index, // allocated only on duplicate distinct nodes
	min_occ:      u64,
	max_occ:      u64,
	supply_count: int,
	first_node:   rules.Node_Index,
}

@(private)
Particle_Summary :: struct {
	members:      [dynamic]Member_Range,
	index:        map[string]int,
	has_wildcard: bool,
	can_empty:    bool,
}

@(private)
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

@(private)
sat_add :: proc "contextless" (a, b: u64) -> u64 {
	if a == UNBOUNDED || b == UNBOUNDED || a > UNBOUNDED - b { return UNBOUNDED }
	return a + b
}

@(private)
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

@(private)
mr_merge_nodes :: proc(b: ^Desc_Builder, dst, src: ^Member_Range) {
	if src.first_node != rules.NONE { mr_add_node(b, dst, src.first_node) }
	for nid in src.extra_nodes { mr_add_node(b, dst, nid) }
}

@(private)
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
	_, val_ptr, just_inserted, merr := map_entry(&ps.index, name)
	if merr != nil {
		db_note_alloc_fail(b)
		return nil, -1, false
	}
	if !just_inserted {
		idx := val_ptr^
		return &ps.members[idx], idx, true
	}
	new_idx := len(ps.members)
	if !db_push(b, &ps.members, Member_Range{name = name, first_node = rules.NONE}) {
		return nil, -1, false
	}
	val_ptr^ = new_idx
	return &ps.members[new_idx], new_idx, false
}

@(private = "file")
ps_merge_seq_member :: proc(
	b: ^Desc_Builder,
	res: ^Particle_Summary,
	name: string,
	min_o, max_o: u64,
	supply: int,
	single_node: rules.Node_Index,
	merge_from: ^Member_Range,
) -> bool {
	m, _, existed := ps_get_or_add(b, res, name)
	if m == nil { return false }
	if max_o > 0 {
		if merge_from != nil { mr_merge_nodes(b, m, merge_from) } else { mr_add_node(b, m, single_node) }
	}
	if existed {
		m.min_occ = sat_add(m.min_occ, min_o)
		m.max_occ = sat_add(m.max_occ, max_o)
		m.supply_count += supply
	} else {
		m.min_occ, m.max_occ, m.supply_count = min_o, max_o, supply
	}
	return true
}

@(private = "file")
record_choice_branch_member :: proc(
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
	if max_o > 0 {
		if merge_from != nil { mr_merge_nodes(b, m, merge_from) } else { mr_add_node(b, m, single_node) }
	}
	if !existed {
		return db_push(b, aggs, Choice_Stats{min_occ = min_o, max_occ = max_o, seen = 1})
	}
	a := &aggs^[idx]
	a.seen += 1
	a.min_occ = min(a.min_occ, min_o)
	a.max_occ = max(a.max_occ, max_o)
	return true
}

// Compositional summary of element occurrence bounds, node types, supply counts, wildcards, and emptyability.
// Flattens nested exclusive choices and aggregates choice bounds in O(total_branch_members).
@(private)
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
		m.first_node = p.node if p_max > 0 else rules.NONE
		m.min_occ, m.max_occ, m.supply_count = p_min, p_max, 1
		res.can_empty = p_min == 0 || p_max == 0
		return res

	case .Seq, .All:
		res = ps_init(b, len(p.children))
		all_empty := true
		for i in 0 ..< len(p.children) {
			ch := &p.children[i]
			if ch.kind == .Elem {
				if ch.min_occ > 0 && ch.max_occ > 0 { all_empty = false }
				if !ps_merge_seq_member(b, &res, ch.name, ch.min_occ, ch.max_occ, 1, ch.node, nil) { return {} }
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
				if !ps_merge_seq_member(b, &res, sm.name, sm.min_occ, sm.max_occ, sm.supply_count, rules.NONE, &sm) { return {} }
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

		for br in flat {
			if br.kind == .Elem {
				if br.min_occ == 0 || br.max_occ == 0 { any_empty = true }
				if !record_choice_branch_member(b, &res, &aggs, br.name, br.min_occ, br.max_occ, br.node, nil) { return {} }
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
				if !record_choice_branch_member(b, &res, &aggs, sm.name, sm.min_occ, sm.max_occ, rules.NONE, &sm) { return {} }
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
		kept := db_keep(b, cm.name)
		if db_failed(b) || !db_push(b, &members_dyn, rules.Member{
			name     = kept,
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

	if root_particle != nil && particle_has_order_constraint(root_particle, 0, b.max_depth) {
		db_record_content_model(b, obj_idx, root_particle, mixed, &sum, members_out[:len(sum.members)])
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

@(private)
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
