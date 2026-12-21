// Object-member indexing, object/unevaluated/XML-order inclusion, and coinductive structural equality for `compare`.
package schema

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
MAX_EVALUATING :: 256 // the nodes `unevaluatedProperties` gathers members from

// The name a witness takes for a member that no property or pattern names.
@(private)
OTHER_NAME :: "zz"

// The positions of an object block's members by name: `first` of a name, then `next` of a position, in member order.
@(private)
Member_Names :: struct {
	first: map[string]int,
	next:  [dynamic]int,
}

@(private, require_results)
member_names :: proc(members: []rules.Member, allocator: runtime.Allocator) -> (m: Member_Names, err: runtime.Allocator_Error) {
	m.first = make(map[string]int, len(members), allocator) or_return
	next, nerr := make([dynamic]int, len(members), allocator)
	if nerr != nil {
		delete(m.first)
		return {}, nerr
	}
	m.next = next
	for i := len(members) - 1; i >= 0; i -= 1 {
		name := members[i].name
		prev, has := m.first[name]
		m.next[i] = prev if has else -1
		m.first[name] = i
	}
	return m, nil
}

@(private, require_results)
first_named :: #force_inline proc "contextless" (m: ^Member_Names, name: string) -> int {
	return m.first[name] or_else -1
}

@(private, require_results)
next_named :: #force_inline proc "contextless" (m: ^Member_Names, k: int) -> int {
	return m.next[k] if k >= 0 && k < len(m.next) else -1
}

@(private)
desc_has_xml_order :: proc "contextless" (d: ^rules.Description) -> bool {
	if d == nil { return false }
	xext, ok := d.ext.(rules.Xml_Schema_Ext)
	return ok && len(xext.content_models) > 0
}

@(private)
object_blocks :: proc(d: ^rules.Description, nodes: []^rules.Node, scratch: runtime.Allocator) -> [dynamic]^rules.Object {
	blocks := make([dynamic]^rules.Object, scratch)
	for n in nodes {
		if n.object >= 0 {
			append(&blocks, &d.objects[n.object])
		}
	}
	return blocks
}

@(private)
member_nodes :: proc(blocks: []^rules.Object, names: []Member_Names, name: string, scratch: runtime.Allocator) -> []rules.Node_Index {
	if len(names) < len(blocks) { return nil }
	out := make([dynamic]rules.Node_Index, scratch)
	for blk, j in blocks {
		node := blk.additional
		for k := first_named(&names[j], name); k >= 0; k = next_named(&names[j], k) {
			if !blk.members[k].only_required {
				node = blk.members[k].node
			}
		}
		if node != rules.NONE {
			append(&out, node)
		}
	}
	return out[:]
}

@(private)
required_in :: proc(blocks: []^rules.Object, names: []Member_Names, name: string) -> bool {
	if len(names) < len(blocks) { return false }
	for blk, j in blocks {
		for k := first_named(&names[j], name); k >= 0; k = next_named(&names[j], k) {
			if blk.members[k].required {
				return true
			}
		}
	}
	return false
}

@(private)
collect_member_names :: proc(blocks: []^rules.Object, scratch: runtime.Allocator) -> ([dynamic]string, map[string]int) {
	listed := make(map[string]int, 16, scratch)
	order := make([dynamic]string, scratch)
	for blk in blocks {
		for m in blk.members {
			if m.name not_in listed {
				listed[m.name] = len(order)
				append(&order, m.name)
			}
		}
	}
	return order, listed
}

@(private)
names_of_blocks :: proc(blocks: []^rules.Object, scratch: runtime.Allocator) -> []Member_Names {
	names, err := make([]Member_Names, len(blocks), scratch)
	if err != nil { return nil }
	for blk, j in blocks {
		m, merr := member_names(blk.members, scratch)
		if merr != nil { return nil }
		names[j] = m
	}
	return names
}

@(private = "file")
attr_blocks :: proc(d: ^rules.Description, nodes: []^rules.Node, scratch: runtime.Allocator) -> ([dynamic]^rules.Object, [dynamic]i32) {
	blocks := make([dynamic]^rules.Object, scratch)
	ids := make([dynamic]i32, scratch)
	for n in nodes {
		if ao, has := rules.node_attributes(n); has {
			append(&blocks, &d.objects[ao])
			append(&ids, ao)
		}
	}
	return blocks, ids
}

@(private, cold)
attrs_included :: #force_no_inline proc(p: ^Prover, ab: []rules.Node_Index, an, bn: []^rules.Node, single_to_branch: bool, depth: int) -> bool {
	has_any := false
	for b in bn {
		if b.attributes > 0 { has_any = true; break }
	}
	if !has_any { return true }
	ablocks, aids := attr_blocks(p.from.d, an, p.scratch)
	for b in bn {
		bo, has_b := rules.node_attributes(b)
		if !has_b { continue }
		if !members_included(p, ablocks[:], &p.to.d.objects[bo], depth) {
			if single_to_branch && len(p.attr_foci) < MAX_FOCI {
				append(&p.attr_foci, Attr_Focus{
					path       = slice.clone(p.path[:], p.scratch),
					from_nodes = slice.clone(ab, p.scratch),
					from_attrs = slice.clone(aids[:], p.scratch),
					to_attr    = bo,
				})
			}
			return false
		}
	}
	return true
}

@(private = "file")
wildcard_covers :: proc "contextless" (have, want: rules.Xml_Wildcard) -> bool {
	if have.process < want.process { return false }
	switch want.ns_rule {
	case .Any:
		return true
	case .Other:
		return have.ns_rule == .Other
	case .List:
		if have.ns_rule != .List { return false }
		for h in have.ns_list {
			if !slice.contains(want.ns_list, h) { return false }
		}
		return true
	}
	return false
}

@(private)
xml_cm_included :: proc(have, want: ^rules.Xml_Content_Model, scratch: runtime.Allocator) -> bool {
	if have.mixed && !want.mixed { return false }
	if have.nullable && !want.nullable { return false }
	if rules.xml_content_model_equal(have, want) { return true }
	if have.linear && want.linear {
		// Exact O(N) inclusion for two flat distinct-element linear sequences.
		w_idx := make(map[string]int, len(want.particles), scratch)
		for wp, j in want.particles {
			if _, merr := map_insert(&w_idx, wp.name, j); merr != nil { return false }
		}
		prev_w := -1
		for hp in have.particles {
			wj, ok := w_idx[hp.name]
			if !ok || wj <= prev_w { return false }
			for k := prev_w + 1; k < wj; k += 1 {
				if want.particles[k].min_occ > 0 { return false }
			}
			wp := want.particles[wj]
			if hp.min_occ < wp.min_occ || hp.max_occ > wp.max_occ { return false }
			prev_w = wj
		}
		for k := prev_w + 1; k < len(want.particles); k += 1 {
			if want.particles[k].min_occ > 0 { return false }
		}
		return true
	}
	if have.linear || want.linear { return false }
	if have.first_mask == 0 || have.accept_mask == 0 { return true }

	// Exact Glushkov NFA language inclusion `L(have) ⊆ L(want)` via bounded product BFS on `(pos_a, mask_b)`.
	MAX_PROD_STATES :: 2048
	State :: struct {
		pos_a:  i8, // -1 = start before first symbol; 0..63 = current position in `have`
		mask_b: u64,
	}
	visited := make(map[State]struct{}, 32, scratch)
	queue := make([dynamic]State, 0, 32, scratch)
	start := State{pos_a = -1, mask_b = 0}
	if _, merr := map_insert(&visited, start, struct{}{}); merr != nil { return false }
	if _, aerr := append(&queue, start); aerr != nil { return false }

	for head := 0; head < len(queue); head += 1 {
		st := queue[head]
		next_a := have.first_mask if st.pos_a < 0 else have.particles[st.pos_a].follow_mask
		if next_a == 0 { continue }
		next_b: u64
		if st.pos_a < 0 {
			next_b = want.first_mask
		} else {
			for mb := st.mask_b; mb != 0; mb &= mb - 1 {
				next_b |= want.particles[intrinsics.count_trailing_zeros(mb)].follow_mask
			}
		}
		for ma := next_a; ma != 0; ma &= ma - 1 {
			ia := intrinsics.count_trailing_zeros(ma)
			pa := &have.particles[ia]
			sb_next := u64(0)
			if pa.is_any {
				for mb := next_b; mb != 0; mb &= mb - 1 {
					ib := intrinsics.count_trailing_zeros(mb)
					pb := &want.particles[ib]
					if pb.is_any && wildcard_covers(pa.wildcard, pb.wildcard) { sb_next |= u64(1) << uint(ib) }
				}
			} else {
				for mb := next_b; mb != 0; mb &= mb - 1 {
					ib := intrinsics.count_trailing_zeros(mb)
					pb := &want.particles[ib]
					if (pb.is_any && pb.wildcard.ns_rule == .Any) || pb.name == pa.name { sb_next |= u64(1) << uint(ib) }
				}
			}
			if sb_next == 0 { return false }
			if ((u64(1) << uint(ia)) & have.accept_mask) != 0 && (sb_next & want.accept_mask) == 0 {
				return false
			}
			ns := State{pos_a = i8(ia), mask_b = sb_next}
			if ns not_in visited {
				if len(visited) >= MAX_PROD_STATES { return false }
				if _, merr := map_insert(&visited, ns, struct{}{}); merr != nil { return false }
				if _, aerr := append(&queue, ns); aerr != nil { return false }
			}
		}
	}
	return true
}

@(private, cold)
xml_order_included :: #force_no_inline proc(p: ^Prover, an: []^rules.Node, to_obj: i32) -> bool {
	want, has_want := rules.xml_content_model_for(p.to.d, to_obj)
	if !has_want { return true }
	for a in an {
		if a.object < 0 { continue }
		if have, has_have := rules.xml_content_model_for(p.from.d, a.object); has_have {
			if xml_cm_included(&have, &want, p.scratch) { return true }
		}
	}
	return prover_refuse(p, "sequence")
}

@(private = "file", cold)
xml_same_order :: #force_no_inline proc(p: ^Prover, x_obj, y_obj: i32) -> bool {
	cm_x, has_x := rules.xml_content_model_for(p.from.d, x_obj)
	cm_y, has_y := rules.xml_content_model_for(p.to.d, y_obj)
	if has_x != has_y { return false }
	return !has_x || rules.xml_content_model_equal(&cm_x, &cm_y)
}

@(private)
unevaluated_block :: proc(d: ^rules.Description, n: ^rules.Node, scratch: runtime.Allocator, materialize := true) -> (^rules.Object, bool, bool) {
	others, holds := n.unevaluated_properties.?
	if !holds {
		return nil, false, false
	}
	members := make([dynamic]rules.Member, scratch)
	patterns := make([dynamic]rules.Pattern, scratch)
	reached := make([dynamic]^rules.Node, scratch)
	append(&reached, n)
	exact := true
	for i := 0; i < len(reached); i += 1 {
		if len(reached) > MAX_EVALUATING {
			return nil, false, false
		}
		x := reached[i]
		exact &&= len(x.any_of) == 0 && len(x.one_of) == 0 && x.cond == {} && x.dynamic_ref == nil && (i == 0 || x.unevaluated_properties == nil)
		if x.object >= 0 {
			o := &d.objects[x.object]
			if o.additional != rules.NONE {
				if !materialize { return nil, true, true }
				obj, oerr := new_clone(rules.Object{additional = rules.NONE, keys = rules.NONE}, scratch)
				return obj, oerr == nil, oerr == nil
			}
			for m in o.members {
				if !m.only_required {
					append(&members, rules.Member{name = m.name, node = rules.NONE})
				}
			}
			for q in o.patterns {
				append(&patterns, rules.Pattern{expression = q.expression, node = rules.NONE})
			}
			for dep in o.dependents {
				exact &&= dep.node == nil
			}
		}
		if id, is := x.ref.?; is && !slice.contains(reached[:], &d.nodes[id]) {
			append(&reached, &d.nodes[id])
		}
		for id in x.all_of {
			if !slice.contains(reached[:], &d.nodes[id]) {
				append(&reached, &d.nodes[id])
			}
		}
	}
	if !materialize { return nil, exact, true }
	obj, oerr := new_clone(rules.Object{members = members[:], patterns = patterns[:], additional = others, keys = rules.NONE}, scratch)
	return obj, exact && oerr == nil, oerr == nil
}

@(private)
members_included :: proc(p: ^Prover, blocks: []^rules.Object, want: ^rules.Object, depth: int) -> bool {
	order, named := collect_member_names(blocks, p.scratch)
	names := names_of_blocks(blocks, p.scratch)
	for m in want.members {
		if m.name not_in named {
			named[m.name] = len(order)
			append(&order, m.name)
		}
		if m.required && !required_in(blocks, names, m.name) { return prover_refuse(p, "required") }
	}
	wanted := names_of_blocks({want}, p.scratch)
	for name in order {
		targets, decided := judging_nodes(p, {want}, wanted, name)
		if !decided { return prover_refuse(p, "patternProperties") }
		if len(targets) > 0 {
			have, _ := judging_nodes(p, blocks, names, name)
			if !included_at(p, tape.Name(name), have, targets, depth) { return false }
		}
	}
	for pat in want.patterns {
		have := make([dynamic]rules.Node_Index, p.scratch)
		for blk in blocks {
			if twin, has := pattern_node(blk.patterns, pat.expression); has {
				if twin != rules.NONE { append(&have, twin) }
			} else if len(blk.patterns) == 0 && blk.additional != rules.NONE {
				append(&have, blk.additional)
			}
		}
		if pat.node != rules.NONE && !included_at(p, tape.Name(name_of_pattern(pat.expression, p.scratch, p.backing)), have[:], nodes_or_none(pat.node, p.scratch), depth) {
			return false
		}
	}
	if want.additional != rules.NONE {
		others := make([dynamic]rules.Node_Index, p.scratch)
		for blk in blocks {
			apart := blk.additional != rules.NONE
			for q in blk.patterns {
				_, shared := pattern_node(want.patterns, q.expression)
				apart &&= shared
			}
			if apart { append(&others, blk.additional) }
		}
		if !included_at(p, tape.Name(OTHER_NAME), others[:], nodes_or_none(want.additional, p.scratch), depth) {
			return false
		}
	}
	if want.keys != rules.NONE {
		have := make([dynamic]rules.Node_Index, p.scratch)
		for blk in blocks {
			if blk.keys != rules.NONE { append(&have, blk.keys) }
		}
		if !included(p, have[:], nodes_or_none(want.keys, p.scratch), depth + 1) { return false }
	}
	for dep in want.dependents {
		if !dependent_kept(p, blocks, dep, depth) { return prover_refuse(p, "dependentRequired") }
	}
	return true
}

@(private = "file")
pattern_node :: proc(patterns: []rules.Pattern, expression: string) -> (rules.Node_Index, bool) {
	for q in patterns {
		if q.expression == expression { return q.node, true }
	}
	return rules.NONE, false
}

@(private)
judging_nodes :: proc(p: ^Prover, blocks: []^rules.Object, names: []Member_Names, name: string) -> ([]rules.Node_Index, bool) {
	if len(names) < len(blocks) { return nil, false }
	nodes := make([dynamic]rules.Node_Index, p.scratch)
	decided := true
	for blk, j in blocks {
		own, is_named := rules.NONE, false
		for k := first_named(&names[j], name); k >= 0; k = next_named(&names[j], k) {
			if !blk.members[k].only_required {
				own, is_named = blk.members[k].node, true
			}
		}
		matched, known := false, true
		for q in blk.patterns {
			hit, judged := name_matches(p, q.expression, name)
			known &&= judged
			if hit && judged {
				matched = true
				if q.node != rules.NONE { append(&nodes, q.node) }
			}
		}
		decided &&= known
		if !is_named && !matched && known { own = blk.additional }
		if own != rules.NONE { append(&nodes, own) }
	}
	return nodes[:], decided
}

@(private = "file")
name_matches :: proc(p: ^Prover, expression, name: string) -> (bool, bool) {
	if !p.re_scratch_ok { return false, false }
	re, cerr := rules.program_of(&p.patterns, expression, p.scratch, p.backing)
	if cerr.kind != .None { return false, false }
	found, err := regex.search(re, name, 0, nil, &p.re_scratch)
	return found, err.kind == .None
}

@(private = "file")
dependent_kept :: proc(p: ^Prover, blocks: []^rules.Object, want: rules.Dependent, depth: int) -> bool {
	for blk in blocks {
		for have in blk.dependents {
			if have.name != want.name { continue }
			names_kept := true
			for n in want.required { names_kept &&= slice.contains(have.required, n) }
			node_kept := true
			if w, wanted := want.node.?; wanted {
				h, has := have.node.?
				node_kept = has && included(p, nodes_or_none(h, p.scratch), nodes_or_none(w, p.scratch), depth + 1)
			}
			if names_kept && node_kept { return true }
		}
	}
	return false
}

// The name a witness takes for a member that `expression` matches.
@(private = "file")
name_of_pattern :: proc(expression: string, scratch, backing: runtime.Allocator) -> string {
	drawn := make([dynamic]string, scratch)
	pattern_samples(&drawn, expression, scratch, backing)
	return drawn[0] if len(drawn) > 0 else OTHER_NAME
}

// Iterative coinductive structural equality check over two `rules.Node` graphs (O(1) native stack).
@(private)
same_node :: proc(p: ^Prover, root_a, root_b: rules.Node_Index) -> bool {
	if root_a == rules.NONE || root_b == rules.NONE {
		return root_a == root_b
	}
	if p.exhausted {
		return false
	}
	work := make([dynamic][2]rules.Node_Index, 0, 16, p.scratch)
	seen := make(map[[2]rules.Node_Index]struct{}, 16, p.scratch)
	append(&work, [2]rules.Node_Index{root_a, root_b})
	return drain_same_work(p, &work, &seen)
}

@(private)
same_patterns_eq :: proc(p: ^Prover, a, b: []rules.Pattern) -> bool {
	if len(a) != len(b) { return false }
	if len(a) == 0 { return true }
	if p.exhausted { return false }
	for pat, i in a {
		if pat.expression != b[i].expression { return false }
	}
	work := make([dynamic][2]rules.Node_Index, 0, len(a), p.scratch)
	for pat, i in a {
		if !queue_pair(&work, pat.node, b[i].node) { return false }
	}
	if len(work) == 0 { return true }
	seen := make(map[[2]rules.Node_Index]struct{}, 16, p.scratch)
	return drain_same_work(p, &work, &seen)
}

@(private = "file")
queue_pair :: proc(work: ^[dynamic][2]rules.Node_Index, a, b: rules.Node_Index) -> bool {
	if a == rules.NONE || b == rules.NONE { return a == b }
	_, err := append(work, [2]rules.Node_Index{a, b})
	return err == nil
}

@(private = "file")
queue_maybe :: proc(work: ^[dynamic][2]rules.Node_Index, a, b: Maybe(rules.Node_Index)) -> bool {
	return queue_pair(work, a.? or_else rules.NONE, b.? or_else rules.NONE)
}

@(private = "file")
queue_slice :: proc(work: ^[dynamic][2]rules.Node_Index, a, b: []rules.Node_Index) -> bool {
	if len(a) != len(b) { return false }
	for x, i in a {
		if !queue_pair(work, x, b[i]) { return false }
	}
	return true
}

@(private = "file")
queue_same_object :: proc(p: ^Prover, x, y: ^rules.Object, work: ^[dynamic][2]rules.Node_Index) -> bool {
	if len(x.members) != len(y.members) || len(x.patterns) != len(y.patterns) || len(x.dependents) != len(y.dependents) {
		return false
	}
	names, nerr := member_names(y.members, p.scratch)
	if nerr != nil { return false }
	for m in x.members {
		first_match, match_count := -1, 0
		for k := first_named(&names, m.name); k >= 0; k = next_named(&names, k) {
			n := y.members[k]
			if n.required == m.required && n.only_required == m.only_required {
				if first_match < 0 { first_match = k }
				match_count += 1
			}
		}
		// Two matching members of one name would let one `y` member go unmatched, so that is not proved equal.
		if match_count != 1 || !queue_pair(work, m.node, y.members[first_match].node) {
			return false
		}
	}
	for pat, i in x.patterns {
		if pat.expression != y.patterns[i].expression || !queue_pair(work, pat.node, y.patterns[i].node) {
			return false
		}
	}
	for dep, i in x.dependents {
		o := y.dependents[i]
		if dep.name != o.name || !slice.equal(dep.required, o.required) || !queue_maybe(work, dep.node, o.node) {
			return false
		}
	}
	return queue_pair(work, x.additional, y.additional) && queue_pair(work, x.keys, y.keys)
}

@(private = "file")
drain_same_work :: proc(p: ^Prover, work: ^[dynamic][2]rules.Node_Index, seen: ^map[[2]rules.Node_Index]struct{}) -> bool {
	for len(work) > 0 {
		pair := pop(work)
		a, b := pair[0], pair[1]
		if a == rules.NONE || b == rules.NONE {
			if a != b { return false }
			continue
		}
		if pair in seen^ {
			continue
		}
		seen[pair] = {}
		if spent(p) {
			return false
		}
		x, y := &p.from.d.nodes[a], &p.to.d.nodes[b]
		if (x.dynamic_ref != nil || y.dynamic_ref != nil) && (len(p.from.d.anchors) > 0 || len(p.to.d.anchors) > 0) {
			return false
		}
		if x.kinds != y.kinds || x.integer_spelled != y.integer_spelled || x.xsd_calendar != y.xsd_calendar || x.xsd_decimal != y.xsd_decimal || x.xsd_nillable != y.xsd_nillable || x.xml_id_role != y.xml_id_role || x.xsd_type_flags != y.xsd_type_flags || x.xsd_builtin != y.xsd_builtin || x.rules != y.rules || x.has_enum != y.has_enum || len(x.enum_of) != len(y.enum_of) {
			return false
		}
		for v, i in x.enum_of {
			if eq, err := rules.value_equal(v, y.enum_of[i], .Last, p.scratch); err != nil || !eq { return false }
		}
		if (x.const_of == nil) != (y.const_of == nil) { return false }
		if x.const_of != nil {
			if eq, err := rules.value_equal(x.const_of, y.const_of, .Last, p.scratch); err != nil || !eq { return false }
		}
		for l in ([3][2][]rules.Node_Index{{x.any_of, y.any_of}, {x.all_of, y.all_of}, {x.one_of, y.one_of}}) {
			if !queue_slice(work, l[0], l[1]) { return false }
		}
		for s in ([?][2]Maybe(rules.Node_Index){
			{x.not, y.not}, {x.cond.test, y.cond.test}, {x.cond.then, y.cond.then}, {x.cond.other, y.cond.other},
			{x.ref, y.ref}, {x.dynamic_ref, y.dynamic_ref}, {x.unevaluated_items, y.unevaluated_items}, {x.unevaluated_properties, y.unevaluated_properties},
		}) {
			if !queue_maybe(work, s[0], s[1]) { return false }
		}
		if x.array < 0 || y.array < 0 {
			if x.array != y.array { return false }
		} else {
			ax, ay := &p.from.d.arrays[x.array], &p.to.d.arrays[y.array]
			if len(ax.keys) != len(ay.keys) { return false }
			for kx, ki in ax.keys {
				if kx.primary != ay.keys[ki].primary || !slice.equal(kx.members, ay.keys[ki].members) { return false }
			}
			if !queue_slice(work, ax.prefix, ay.prefix) || !queue_pair(work, ax.items, ay.items) ||
				ax.min_contains != ay.min_contains || ax.max_contains != ay.max_contains ||
				(ax.contains != nil && ax.evaluates_contains != ay.evaluates_contains) || !queue_maybe(work, ax.contains, ay.contains) {
				return false
			}
		}
		if x.object < 0 || y.object < 0 {
			if x.object != y.object { return false }
		} else {
			if !queue_same_object(p, &p.from.d.objects[x.object], &p.to.d.objects[y.object], work) { return false }
			if p.has_xml_order && !xml_same_order(p, x.object, y.object) { return false }
		}
		if (x.attributes | y.attributes) != 0 {
			if x.attributes <= 0 || y.attributes <= 0 {
				if x.attributes != y.attributes { return false }
			} else if !queue_same_object(p, &p.from.d.objects[x.attributes - 1], &p.to.d.objects[y.attributes - 1], work) {
				return false
			}
		}
	}
	return true
}
