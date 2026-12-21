// Conjoins `allOf` and `$ref` chains into single verdict nodes and inlines simple single `patternProperties`.
package check

import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/schema/rules"

@(private)
Conjoined :: struct {
	node:    rules.Node_Index, // conjoined node, or `rules.NONE` if not conjoined
	refused: bool,             // the closure holds a conjunct that cannot be conjoined, so every closure holding it fails too
}

// Copies the node, array and object tables of `src` into `vec_alloc`, which the conjunction and the settling of
// `unevaluated*` append to and rewrite in place, and shares everything they only read. Settles statically-known
// `unevaluatedProperties`/`unevaluatedItems`, compiles inline single patterns, and returns the working
// `rules.Description`.
@(private)
conjoin_description :: proc(b: ^Builder, src: ^rules.Description, arena, tables, vec_alloc: runtime.Allocator) -> (d: rules.Description) {
	cerr: runtime.Allocator_Error
	d, cerr = rules.clone_description_shallow(src, vec_alloc, copy_meta = false, headroom = true)
	if cerr != nil {
		refuse_plan(b, .No_Memory)
		return {}
	}
	has_uneval := false
	for &cn in d.nodes {
		if cn.unevaluated_properties != nil || cn.unevaluated_items != nil {
			has_uneval = true
			break
		}
	}
	reachable_objs, rerr := make([]bool, len(d.objects), tables)
	if rerr != nil {
		refuse_plan(b, .No_Memory)
		return d
	}
	if has_uneval {
		order := reached_first(b, &d, tables)
		if b.err.kind != .None { return d }
		settled, serr := make([]bool, len(d.nodes), tables)
		if serr != nil {
			refuse_plan(b, .No_Memory)
			return d
		}
		seen := make(map[rules.Node_Index]bool, 16, b.p.allocator)
		stack := make([dynamic]rules.Node_Index, b.p.allocator)
		defer delete(seen)
		defer delete(stack)
		for node in order {
			settle_unevaluated(b, &d, node, settled, &seen, &stack)
			if b.err.kind != .None { return d }
			settled[node] = true
			if oi := d.nodes[node].object; oi >= 0 && int(oi) < len(reachable_objs) {
				reachable_objs[oi] = true
			}
		}
	} else {
		for &cn in d.nodes {
			if oi := cn.object; oi >= 0 && int(oi) < len(reachable_objs) {
				reachable_objs[oi] = true
			}
		}
	}
	inline_patterns(b, &d, arena, tables, reachable_objs)
	return d
}

@(private = "file")
pattern_collides :: proc(b: ^Builder, re: ^regex.Regex, text: string, scratch: ^regex.Scratch) -> (collides: bool, fatal: bool) {
	found, err := regex.search(re, text, 0, nil, scratch)
	if err.kind == .Memory {
		refuse_plan(b, .No_Memory)
		return false, true
	}
	return err.kind != .None || found, false
}

// Inlines a single `patternProperties` on an object when it does not collide with any named member.
@(private = "file")
inline_patterns :: proc(b: ^Builder, d: ^rules.Description, arena, tables: runtime.Allocator, reachable_objs: []bool) {
	scratch: regex.Scratch
	scratch_ready := false
	defer if scratch_ready { regex.scratch_destroy(&scratch) }
	for &o, idx in d.objects {
		if idx >= len(reachable_objs) || !reachable_objs[idx] || len(o.patterns) != 1 { continue }
		if !scratch_ready {
			serr: regex.Error
			scratch, serr = regex.scratch_make(tables)
			if serr.kind != .None {
				refuse_plan(b, .No_Memory)
				return
			}
			scratch_ready = true
		}
		p := o.patterns[0]
		re, rerr := rules.program_of(&b.programs, p.expression, arena, tables, automaton = false)
		if rerr.kind != .None {
			refuse_plan(b, .No_Memory if rerr.kind == .Memory else .Unsupported, "patternProperties")
			return
		}
		collides, fatal := false, false
		for m in o.members {
			if collides, fatal = pattern_collides(b, re, m.name, &scratch); fatal { return }
			if collides { break }
		}
		if !collides {
			outer_dep: for dep in o.dependents {
				if collides, fatal = pattern_collides(b, re, dep.name, &scratch); fatal { return }
				if collides { break }
				for req in dep.required {
					if collides, fatal = pattern_collides(b, re, req, &scratch); fatal { return }
					if collides { break outer_dep }
				}
			}
		}
		if !collides && !put_checked(b, &b.inline, i32(idx), Inline_Pattern{expression = clone_str(b, arena, p.expression), node = p.node, regex = re}) { return }
	}
}

// Attempts to conjoin a plain `allOf` + `$ref` node into a single combined `rules.Node_Index` for verdict-only mode.
@(private)
conjoin_verdict :: proc(b: ^Builder, d: ^rules.Description, arena, tables: runtime.Allocator, node: rules.Node_Index) -> rules.Node_Index {
	if cached, seen := b.conjoined[block_key(nil, i32(node), b.scope)]; seen { return cached.node }
	// The `allOf` conjuncts are conjoined first, deepest first, so each node's closure walk stops at
	// conjuncts already conjoined and a chain of `allOf` costs one step per level.
	order := make([dynamic]rules.Node_Index, tables)
	queued := make(map[rules.Node_Index]bool, 16, tables)
	queue_conj :: proc(b: ^Builder, d: ^rules.Description, order: ^[dynamic]rules.Node_Index, queued: ^map[rules.Node_Index]bool, a: rules.Node_Index) -> bool {
		if a == rules.NONE || a in queued^ { return true }
		if an := &d.nodes[a]; (len(an.all_of) == 0 && len(an.any_of) != 1 && len(an.one_of) != 1) || !conjoinable_node(an) { return true }
		if block_key(nil, i32(a), b.scope) in b.conjoined { return true }
		return push_checked(b, order, a) && put_checked(b, queued, a, true)
	}
	if !push_checked(b, &order, node) || !put_checked(b, &queued, node, true) { return rules.NONE }
	for i := 0; i < len(order); i += 1 {
		cn := &d.nodes[order[i]]
		for a in cn.all_of {
			if !queue_conj(b, d, &order, &queued, a) { return rules.NONE }
		}
		if len(cn.any_of) == 1 && !queue_conj(b, d, &order, &queued, cn.any_of[0]) { return rules.NONE }
		if len(cn.one_of) == 1 && !queue_conj(b, d, &order, &queued, cn.one_of[0]) { return rules.NONE }
	}
	for i := len(order) - 1; i > 0; i -= 1 {
		_ = conjoin_node(b, d, arena, tables, order[i])
	}
	return conjoin_node(b, d, arena, tables, node)
}

@(private = "file")
conjoin_node :: proc(b: ^Builder, d: ^rules.Description, arena, tables: runtime.Allocator, node: rules.Node_Index) -> rules.Node_Index {
	ck := block_key(nil, i32(node), b.scope)
	if cached, seen := b.conjoined[ck]; seen { return cached.node }
	if !put_checked(b, &b.conjoined, ck, Conjoined{node = rules.NONE}) { return rules.NONE }
	n := &d.nodes[node]
	if len(n.all_of) == 0 && len(n.any_of) == 0 && len(n.one_of) == 0 && n.ref == nil && n.dynamic_ref == nil { return rules.NONE }
	if !conjoinable_node(n) { return refuse_conjoin(b, ck) }
	Stack_Item :: struct {
		node:  rules.Node_Index,
		scope: i32,
	}
	push_scoped :: proc(b: ^Builder, d: ^rules.Description, stack: ^[dynamic]Stack_Item, base_scope: i32, target: rules.Node_Index) -> bool {
		sv := b.scope
		b.scope = base_scope
		enter_scope(b, d, target)
		ts := b.scope
		b.scope = sv
		return push_checked(b, stack, Stack_Item{target, ts})
	}
	parts := make([dynamic]rules.Node_Index, b.p.allocator)
	vis := make(map[Block_Key]bool, 16, b.p.allocator)
	stack := make([dynamic]Stack_Item, b.p.allocator)
	defer delete(parts)
	defer delete(vis)
	defer delete(stack)
	if !push_scoped(b, d, &stack, b.scope, node) { return rules.NONE }
	for len(stack) > 0 {
		it := pop(&stack)
		cur := it.node
		cur_vk := block_key(nil, i32(cur), it.scope)
		if cur == rules.NONE || vis[cur_vk] { continue }
		if !put_checked(b, &vis, cur_vk, true) { return rules.NONE }
		cn := &d.nodes[cur]
		// Do not flatten across distinct schema resources when dynamic anchors exist.
		refused := len(d.anchors) > 0 && cn.resource != n.resource
		// A conjunct already settled stands in for its whole closure, which this closure holds too.
		if done, seen := b.conjoined[cur_vk]; seen && cur != node && !refused {
			if done.refused {
				refused = true
			} else if done.node != rules.NONE {
					if !push_checked(b, &parts, done.node) { return rules.NONE }
					continue
				}
		}
		if refused || !conjunct_conjoinable(d, cn) { return refuse_conjoin(b, ck) }
		if !push_checked(b, &parts, cur) { return rules.NONE }
		if r, has := cn.ref.?; has && !push_scoped(b, d, &stack, it.scope, r) { return rules.NONE }
		if dr, has := cn.dynamic_ref.?; has {
			sv := b.scope
			b.scope = it.scope
			target := dynamic_target(b, d, cn, dr)
			b.scope = sv
			if !push_scoped(b, d, &stack, it.scope, target) { return rules.NONE }
		}
		for a in cn.all_of {
			if !push_checked(b, &stack, Stack_Item{a, it.scope}) { return rules.NONE }
		}
		if len(cn.any_of) == 1 && !push_checked(b, &stack, Stack_Item{cn.any_of[0], it.scope}) { return rules.NONE }
		if len(cn.one_of) == 1 && !push_checked(b, &stack, Stack_Item{cn.one_of[0], it.scope}) { return rules.NONE }
	}
	if len(parts) <= 1 { return rules.NONE }
	merged := rules.Node{kinds = rules.kinds_of(d, parts[:]), array = -1, object = -1, resource = n.resource}
	if merged.kinds == {} {
		has_false := false
		for pid in parts {
			if d.nodes[pid].kinds == {} { has_false = true; break }
		}
		if !has_false { return refuse_conjoin(b, ck) }
	}
	obj_parts := make([dynamic]i32, b.p.allocator)
	arr_parts := make([dynamic]i32, b.p.allocator)
	attr_parts := make([dynamic]i32, b.p.allocator)
	defer delete(obj_parts)
	defer delete(arr_parts)
	defer delete(attr_parts)
	for pid in parts {
		pn := &d.nodes[pid]
		if pn.xsd_type_flags != {} || pn.xsd_builtin != 0 || pn.xsd_nillable || pid in b.node_xml_type {
			return refuse_conjoin(b, ck)
		}
		merged.integer_spelled ||= pn.integer_spelled && .Number not_in pn.kinds
		merged.xsd_calendar ||= pn.xsd_calendar
		merged.xsd_decimal ||= pn.xsd_decimal
		if pn.xml_id_role != .None {
			if merged.xml_id_role != .None && merged.xml_id_role != pn.xml_id_role {
				return refuse_conjoin(b, ck)
			}
			merged.xml_id_role = pn.xml_id_role
		}
		r, clash := rules.merged(&merged, pn.rules)
		if clash != "" { return refuse_conjoin(b, ck) }
		merged.rules = r
		if pn.has_enum || pn.const_of != nil {
			if merged.has_enum || merged.const_of != nil { return refuse_conjoin(b, ck) }
			merged.has_enum, merged.enum_of, merged.const_of = pn.has_enum, pn.enum_of, pn.const_of
		}
		if pn.object >= 0 && !push_checked(b, &obj_parts, pn.object) { return rules.NONE }
		if pn.array >= 0 && !push_checked(b, &arr_parts, pn.array) { return rules.NONE }
		if ao, has_a := rules.node_attributes(pn); has_a && !push_checked(b, &attr_parts, ao) { return rules.NONE }
	}
	if len(obj_parts) > 0 {
		if len(b.obj_cms) > 0 && len(obj_parts) > 1 && any_obj_in_map(obj_parts[:], b.obj_cms) {
			return refuse_conjoin(b, ck)
		}
		obj_idx, ok := conjoin_objects(b, d, tables, obj_parts[:])
		if !ok { return refuse_conjoin(b, ck) }
		merged.object = obj_idx
	}
	if len(arr_parts) > 0 {
		arr_idx, ok := conjoin_arrays(b, d, tables, arr_parts[:])
		if !ok { return refuse_conjoin(b, ck) }
		merged.array = arr_idx
	}
	if len(attr_parts) > 0 {
		if len(b.obj_attr_wcs) > 0 && len(attr_parts) > 1 && any_obj_in_map(attr_parts[:], b.obj_attr_wcs) {
			return refuse_conjoin(b, ck)
		}
		attr_idx, ok := conjoin_objects(b, d, tables, attr_parts[:])
		if !ok { return refuse_conjoin(b, ck) }
		merged.attributes = attr_idx + 1
	}
	new_idx := rules.Node_Index(len(d.nodes))
	if !push_checked(b, &d.nodes, merged) || !put_checked(b, &b.conjoined, ck, Conjoined{node = new_idx}) { return rules.NONE }
	return new_idx
}

// Marks the closure of `ck` as holding a conjunct that cannot be conjoined.
@(private = "file")
refuse_conjoin :: proc(b: ^Builder, ck: Block_Key) -> rules.Node_Index {
	put_checked(b, &b.conjoined, ck, Conjoined{node = rules.NONE, refused = true})
	return rules.NONE
}

@(private = "file")
conjoinable_node :: proc "contextless" (n: ^rules.Node) -> bool {
	return len(n.any_of) <= 1 && len(n.one_of) <= 1 && n.not == nil && n.cond == {} && n.unevaluated_items == nil && n.unevaluated_properties == nil && !n.rules.unique && !arm_operands(n)
}

@(private = "file")
obj_conjoinable :: proc "contextless" (o: ^rules.Object) -> bool {
	if len(o.patterns) > 0 { return false }
	for dep in o.dependents {
		if dep.node != nil { return false }
	}
	return true
}

@(private = "file")
conjunct_conjoinable :: proc "contextless" (d: ^rules.Description, n: ^rules.Node) -> bool {
	if !conjoinable_node(n) { return false }
	if n.object >= 0 && !obj_conjoinable(&d.objects[n.object]) { return false }
	if ao, has_a := rules.node_attributes(n); has_a && !obj_conjoinable(&d.objects[ao]) { return false }
	return n.array < 0 || (d.arrays[n.array].contains == nil && len(d.arrays[n.array].keys) == 0)
}

@(private = "file")
conjoin_objects :: proc(b: ^Builder, d: ^rules.Description, tables: runtime.Allocator, ids: []i32) -> (i32, bool) {
	if len(ids) == 1 { return ids[0], true }
	if b.merged >= MAX_MERGED_MEMBERS { return -1, false }
	by_name := make(map[string]int, 16, tables)
	members := make([dynamic]rules.Member, tables)
	deps := make([dynamic]rules.Dependent, tables)
	additional, keys := rules.Node_Index(rules.NONE), rules.Node_Index(rules.NONE)
	for id in ids {
		o := &d.objects[id]
		ok: bool
		if additional, ok = conjoin_pair(b, d, tables, additional, o.additional); !ok { return -1, false }
		if keys, ok = conjoin_pair(b, d, tables, keys, o.keys); !ok { return -1, false }
		for dep in o.dependents {
			if len(dep.required) > 0 && !push_checked(b, &deps, dep) { return -1, false }
		}
		for m in o.members {
			if idx, exists := by_name[m.name]; exists {
				existing := &members[idx]
				existing.required ||= m.required
				if m.only_required { continue }
				if existing.only_required {
					existing.node, existing.only_required = m.node, false
				} else {
					pair, pok := conjoin_pair(b, d, tables, existing.node, m.node)
					if !pok { return -1, false }
					existing.node = pair
				}
			} else {
				if !put_checked(b, &by_name, m.name, len(members)) || !push_checked(b, &members, m) { return -1, false }
			}
		}
	}
	// Apply each object's `additionalProperties` to any member not explicitly declared in THAT object.
	declared: []bool
	for id in ids {
		o := &d.objects[id]
		if o.additional == rules.NONE { continue }
		if declared == nil {
			derr: runtime.Allocator_Error
			declared, derr = make([]bool, len(members), tables)
			if derr != nil {
				refuse_plan(b, .No_Memory)
				return -1, false
			}
		} else {
			slice.zero(declared)
		}
		for om in o.members {
			if !om.only_required { declared[by_name[om.name]] = true }
		}
		for &m, i in members {
			if m.only_required || declared[i] { continue }
			pair, ok := conjoin_pair(b, d, tables, m.node, o.additional)
			if !ok { return -1, false }
			m.node = pair
		}
	}
	b.merged += len(members)
	idx := i32(len(d.objects))
	if !push_checked(b, &d.objects, rules.Object{members = members[:], additional = additional, keys = keys, dependents = deps[:]}) { return -1, false }
	return idx, true
}

@(private = "file")
conjoin_arrays :: proc(b: ^Builder, d: ^rules.Description, tables: runtime.Allocator, ids: []i32) -> (i32, bool) {
	if len(ids) == 1 { return ids[0], true }
	max_prefix := 0
	for id in ids {
		max_prefix = max(max_prefix, len(d.arrays[id].prefix))
	}
	prefix, perr := make([]rules.Node_Index, max_prefix, tables)
	if perr != nil {
		refuse_plan(b, .No_Memory)
		return -1, false
	}
	for i in 0 ..< max_prefix {
		acc := rules.Node_Index(rules.NONE)
		for id in ids {
			a := &d.arrays[id]
			sub := a.prefix[i] if i < len(a.prefix) else a.items
			ok: bool
			if acc, ok = conjoin_pair(b, d, tables, acc, sub); !ok { return -1, false }
		}
		prefix[i] = acc
	}
	items := rules.Node_Index(rules.NONE)
	for id in ids {
		ok: bool
		if items, ok = conjoin_pair(b, d, tables, items, d.arrays[id].items); !ok { return -1, false }
	}
	idx := i32(len(d.arrays))
	if !push_checked(b, &d.arrays, rules.Array{prefix = prefix, items = items}) { return -1, false }
	return idx, true
}

@(private = "file")
conjoin_pair :: proc(b: ^Builder, d: ^rules.Description, tables: runtime.Allocator, a, c: rules.Node_Index) -> (rules.Node_Index, bool) {
	if a == rules.NONE || judges_nothing(b, d, a) { return c, true }
	if c == rules.NONE || judges_nothing(b, d, c) { return a, true }
	if a == c { return a, true }
	if len(d.anchors) > 0 && d.nodes[a].resource != d.nodes[c].resource { return rules.NONE, false }
	key := [2]rules.Node_Index{min(a, c), max(a, c)}
	if cached, ok := b.pairs[key]; ok { return cached, true }
	all_of, err := make([]rules.Node_Index, 2, tables)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return rules.NONE, false
	}
	all_of[0], all_of[1] = a, c
	idx := rules.Node_Index(len(d.nodes))
	if !push_checked(b, &d.nodes, rules.Node{kinds = rules.EVERY_KIND, array = -1, object = -1, all_of = all_of, resource = d.nodes[a].resource}) || !put_checked(b, &b.pairs, key, idx) { return rules.NONE, false }
	return idx, true
}

@(private = "file", cold)
any_obj_in_map :: #force_no_inline proc(ids: []i32, m: map[i32]i32) -> bool {
	for oid in ids {
		if oid in m { return true }
	}
	return false
}
