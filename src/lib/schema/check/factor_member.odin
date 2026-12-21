// Factored member indexing, constraint compilation, and discriminator table builder.
package check

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

@(private = "file")
Disc_Entry :: struct {
	key:  string,
	part: u8,
}

@(private)
Factored_Constraint :: struct {
	node:     rules.Node_Index,
	part:     u8,
	scope:    i32,
	k_step:   tape.Step,
	k_arg:    string,
	elem_idx: int,
}

@(private = "file")
Member_Hit :: struct {
	next:       i32,
	part:       u8,
	member_idx: i32,
}

@(private)
Member_Index :: struct {
	heads:     []i32,
	hits:      [dynamic]Member_Hit,
	pat_parts: u64,
	add_parts: u64,
}

// Pre-indexes object members and `const` entries by name in ascending `(part, member_idx)` order so `build_factor_member`
// touches only parts that actually mention the member (plus pattern/additional fallback parts).
@(private)
build_member_index :: proc(fb: ^Factor_Build, name_to_idx: map[string]i32, n_names: int) -> (mi: Member_Index, ok: bool) {
	b, d := fb.b, fb.d
	heads, herr := make([]i32, n_names, b.tables)
	if herr != nil {
		refuse_plan(b, .No_Memory)
		return {}, false
	}
	total_hits := 0
	for pt in fb.parts {
		if pt.is_presence || pt.is_contains { continue }
		if pt.is_const {
			total_hits += len(pt.const_vals)
		} else if pt.obj >= 0 {
			total_hits += len(d.objects[pt.obj].members)
		}
	}
	hits, hierr := make([dynamic]Member_Hit, 0, total_hits, b.tables)
	if hierr != nil {
		refuse_plan(b, .No_Memory)
		return {}, false
	}
	add_hit :: proc(b: ^Builder, hits: ^[dynamic]Member_Hit, heads: []i32, nidx: i32, part: u8, member_idx: i32) -> bool {
		if _, aerr := append(hits, Member_Hit{next = heads[nidx], part = part, member_idx = member_idx}); aerr != nil {
			refuse_plan(b, .No_Memory)
			return false
		}
		heads[nidx] = i32(len(hits))
		return true
	}
	pat_parts, add_parts := u64(0), u64(0)
	#reverse for pt, pi in fb.parts {
		if pt.is_presence || pt.is_contains { continue }
		bit := u64(1) << uint(pi)
		if pt.is_const {
			#reverse for mv, idx in pt.const_vals {
				if !add_hit(b, &hits, heads, name_to_idx[mv.key], u8(pi), i32(idx)) { return {}, false }
			}
			continue
		}
		if pt.obj < 0 { continue }
		o := &d.objects[pt.obj]
		if len(o.patterns) > 0 { pat_parts |= bit }
		if pt.add_false || pt.add_node != rules.NONE { add_parts |= bit }
		#reverse for m, idx in o.members {
			if m.only_required { continue }
			if !add_hit(b, &hits, heads, name_to_idx[m.name], u8(pi), i32(idx)) { return {}, false }
		}
	}
	return {heads = heads, hits = hits, pat_parts = pat_parts, add_parts = add_parts}, true
}

@(private)
build_factor_member :: proc(fb: ^Factor_Build, mi: ^Member_Index, name: string, name_idx: int, pat_mask: u8, unnamed: bool) -> (^Factor_Member, bool) #no_bounds_check {
	d := fb.d
	fm, err := new(Factor_Member, fb.arena)
	if err != nil {
		refuse_plan(fb.b, .No_Memory)
		return nil, false
	}
	reset_member_lists(fb.b)
	cons := make([dynamic]Factored_Constraint, fb.b.member)
	refuse_sites := make([dynamic]Member_Site, fb.b.member)

	cur := i32(0) if unnamed else mi.heads[name_idx]
	active_mask := (mi.pat_parts if pat_mask != 0 else u64(0)) | mi.add_parts
	for h := cur; h > 0; h = mi.hits[h - 1].next {
		active_mask |= u64(1) << mi.hits[h - 1].part
	}

	for m := active_mask; m != 0; m &= m - 1 {
		pi := int(intrinsics.count_trailing_zeros(m))
		bit := u64(1) << uint(pi)
		pt := fb.parts[pi]
		if !unnamed && pt.is_const {
			for cur > 0 && int(mi.hits[cur - 1].part) == pi {
				mv := pt.const_vals[mi.hits[cur - 1].member_idx]
				cur = mi.hits[cur - 1].next
				c_node := const_member_node(fb.b, d, fb.tables, mv.value)
				if c_node == rules.NONE { return nil, false }
				fb_append(fb, &cons, Factored_Constraint{node = c_node, part = u8(pi), scope = pt.scope, k_step = tape.Name("properties"), k_arg = name, elem_idx = -1})
			}
			continue
		}
		o := &d.objects[pt.obj]
		matched := false
		if !unnamed {
			for cur > 0 && int(mi.hits[cur - 1].part) == pi {
				mem := o.members[mi.hits[cur - 1].member_idx]
				cur = mi.hits[cur - 1].next
				matched = true
				if !pt.no_eval { fm.evals |= bit }
				fb_append(fb, &cons, Factored_Constraint{node = mem.node, part = u8(pi), scope = pt.scope, k_step = tape.Name("properties"), k_arg = name, elem_idx = -1})
			}
		}
		if (mi.pat_parts & bit) != 0 && pat_mask != 0 {
			for p in o.patterns {
				pidx := -1
				for expr, k in fb.patterns {
					if expr == p.expression {
						pidx = k
						break
					}
				}
				if pidx >= 0 && (pat_mask & (u8(1) << uint(pidx))) != 0 {
					matched = true
					if !pt.no_eval { fm.evals |= bit }
					fb_append(fb, &cons, Factored_Constraint{node = p.node, part = u8(pi), scope = pt.scope, k_step = tape.Name("patternProperties"), k_arg = p.expression, elem_idx = -1})
				}
			}
		}
		if !matched && (mi.add_parts & bit) != 0 {
			add_kw := "unevaluatedProperties" if pt.add_uneval else "additionalProperties"
			if pt.add_false {
				fm.refuse |= bit
				add_site := UNEVALUATED_PROPERTIES[:] if pt.add_uneval else ADDITIONAL[:]
				fb_append(fb, &refuse_sites, Member_Site{parts = bit, site = add_site})
			} else if pt.add_node != rules.NONE {
				if !pt.no_eval { fm.evals |= bit }
				fb_append(fb, &cons, Factored_Constraint{node = pt.add_node, part = u8(pi), scope = pt.scope, k_step = tape.Name(add_kw), elem_idx = -1})
			}
		}
	}
	return compile_member_constraints(fb, fm, cons[:], refuse_sites[:])
}

@(private = "file")
constraint_site :: proc(b: ^Builder, arena: runtime.Allocator, c: Factored_Constraint, words: []string) -> []tape.Step {
	has_arg := len(c.k_arg) > 0 || c.elem_idx >= 0
	out, err := make([]tape.Step, 1 + len(words) + (1 if has_arg else 0), arena)
	if err != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	out[0] = c.k_step
	at := 1
	if len(c.k_arg) > 0 {
		out[at] = tape.Name(clone_str(b, arena, c.k_arg))
		at += 1
	} else if c.elem_idx >= 0 {
		out[at] = tape.Index(c.elem_idx)
		at += 1
	}
	for w, i in words {
		out[at + i] = tape.Name(w)
	}
	return out
}

@(private = "file")
append_member_site :: proc(b: ^Builder, list: ^[dynamic]Member_Site, bit: u64, site: []tape.Step) {
	for &ms in list^ {
		if tape.steps_equal(ms.site, site) {
			ms.parts |= bit
			return
		}
	}
	push_checked(b, list, Member_Site{parts = bit, site = site})
}

@(private)
compile_member_constraints :: proc(fb: ^Factor_Build, fm: ^Factor_Member, cons: []Factored_Constraint, pre_refuse_sites: []Member_Site = nil) -> (^Factor_Member, bool) {
	b, d, arena := fb.b, fb.d, fb.arena
	if !fb.ok || b.err.kind != .None { return nil, false }
	if len(cons) == 0 && len(pre_refuse_sites) == 0 { return fm, true }
	ref_sites := make([dynamic]Member_Site, b.member)
	for rs in pre_refuse_sites {
		append_member_site(b, &ref_sites, rs.parts, rs.site)
	}
	disc_entries := make([dynamic]Disc_Entry, b.member)
	disc_parts := u64(0)
	table_leaf_list := make([dynamic]Factor_Leaf, b.member)
	Leaf_Build :: struct {
		leaf:  i32,
		parts: u64,
		sites: [dynamic]Member_Site,
	}
	leaf_list := make([dynamic]Leaf_Build, b.member)
	res_cons := make([dynamic]Resolved_Cons, b.member)
	has_keys_cons := false

	for c in cons {
		bit := u64(1) << c.part
		if (fm.refuse & bit) != 0 { continue }
		saved_sc := b.scope
		b.scope = c.scope
		clear(&b.resolve_words)
		end_node := resolve_end(b, d, c.node, &b.resolve_words)
		eff_scope := b.scope
		b.scope = saved_sc
		if end_node == rules.NONE { continue }
		c_site := constraint_site(b, arena, c, b.resolve_words[:])
		if b.err.kind != .None { return nil, false }
		cn := &d.nodes[end_node]
		if cn.kinds == {} {
			fm.refuse |= bit
			append_member_site(b, &ref_sites, bit, c_site)
			continue
		}
		b.scope = eff_scope
		if judges_nothing(b, d, end_node) {
			b.scope = saved_sc
			continue
		}
		is_plain_leaf := !holds(b, d, end_node) && cn.object < 0 && cn.array < 0 && cn.attributes == 0
		if is_plain_leaf {
			leaf_id := node_leaf(b, d, end_node, arena)
			b.scope = saved_sc
			if b.err.kind != .None { return nil, false }
			if leaf_id == 0 { continue }
			l := &b.leaves[leaf_id - 1]
			is_disc := l.flags & {.Has_Enum, .Xsd_Calendar, .Integer_Spelled, .Xsd_Decimal, .Xml_Id, .Xml_Idref} == {.Has_Enum} && !l.minimum.set && !l.maximum.set && !l.multiple_of.set && l.pattern == nil && l.formats == {} && l.min_length == 0 && l.max_length == max(u64) && l.min_items == 0 && l.max_items == max(u64) && l.min_members == 0 && l.max_members == max(u64) && (disc_parts & bit) == 0 && enum_keys_fit_kinds(l)
			if is_disc && len(l.enum_keys) > 0 {
				disc_parts |= bit
				for k in l.enum_keys {
					fb_append(fb, &disc_entries, Disc_Entry{key = k, part = c.part})
				}
				ms, merr := make([]Member_Site, 1, arena)
				if merr != nil {
					refuse_plan(b, .No_Memory)
					return nil, false
				}
				ms[0] = {parts = bit, site = c_site}
				fb_append(fb, &table_leaf_list, Factor_Leaf{leaf = leaf_id, parts = bit, sites = ms})
				continue
			}
			merged_leaf := false
			for &fl in leaf_list {
				if fl.leaf == leaf_id {
					fl.parts |= bit
					append_member_site(b, &fl.sites, bit, c_site)
					merged_leaf = true
					break
				}
			}
			if !merged_leaf {
				slist := make([dynamic]Member_Site, b.member)
				fb_append(fb, &slist, Member_Site{parts = bit, site = c_site})
				fb_append(fb, &leaf_list, Leaf_Build{leaf = leaf_id, parts = bit, sites = slist})
			}
			continue
		}
		keys_only := is_keys_only_node(b, d, arena, end_node)
		b.scope = saved_sc
		if keys_only { has_keys_cons = true }
		fb_append(fb, &res_cons, Resolved_Cons{end_node = end_node, part = c.part, scope = eff_scope, site = c_site, is_keys = keys_only})
	}

	if len(ref_sites) > 0 { fm.refuse_sites = clone_slice(b, ref_sites[:], arena) }
	if len(table_leaf_list) > 0 {
		tl, tlerr := make([]Factor_Leaf, len(table_leaf_list), arena)
		if tlerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		copy(tl, table_leaf_list[:])
		fm.table_leaves = tl
	}

	choice_nodes := make([dynamic]Choice_Node, b.member)
	add_choice_node :: proc(fb: ^Factor_Build, list: ^[dynamic]Choice_Node, node: rules.Node_Index, scope: i32, bit: u64, site: []tape.Step) {
		for &ch in list^ {
			if ch.node == node && ch.scope == scope {
				ch.parts |= bit
				append_member_site(fb.b, &ch.sites, bit, site)
				return
			}
		}
		sl := make([dynamic]Member_Site, fb.b.member)
		fb_append(fb, &sl, Member_Site{parts = bit, site = site})
		fb_append(fb, list, Choice_Node{node = node, scope = scope, parts = bit, sites = sl})
	}

	if len(res_cons) > 0 {
		if !has_keys_cons {
			for rc in res_cons {
				add_choice_node(fb, &choice_nodes, rc.end_node, rc.scope, u64(1) << rc.part, rc.site)
			}
		} else if !fuse_keys_constraints(fb, res_cons[:], &choice_nodes, add_choice_node) {
			return nil, false
		}
	}

	if len(disc_entries) > 0 {
		fm.table = build_factor_table(b, arena, disc_entries[:], disc_parts)
	}
	if len(leaf_list) > 0 {
		leaves, lerr := make([]Factor_Leaf, len(leaf_list), arena)
		if lerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		for fl, i in leaf_list {
			leaves[i] = {leaf = fl.leaf, parts = fl.parts, sites = clone_slice(b, fl.sites[:], arena)}
		}
		fm.leaves = leaves
	}
	if len(choice_nodes) > 0 {
		choices, cerr := make([]Factor_Choice, len(choice_nodes), arena)
		if cerr != nil {
			refuse_plan(b, .No_Memory)
			return nil, false
		}
		saved_sc := b.scope
		for ch, i in choice_nodes {
			b.scope = ch.scope
			rec := arm_record(b, d, arena, ch.node, nil)
			if b.err.kind != .None {
				b.scope = saved_sc
				return nil, false
			}
			choices[i] = {record = rec, parts = ch.parts, sites = clone_slice(b, ch.sites[:], arena)}
		}
		b.scope = saved_sc
		fm.choices = choices
	}
	if !fb.ok || b.err.kind != .None { return nil, false }
	return fm, true
}

@(private = "file")
Resolved_Cons :: struct {
	end_node: rules.Node_Index,
	part:     u8,
	scope:    i32,
	site:     []tape.Step,
	is_keys:  bool,
}

@(private = "file")
Choice_Node :: struct {
	node:  rules.Node_Index,
	scope: i32,
	parts: u64,
	sites: [dynamic]Member_Site,
}

@(private = "file")
fuse_keys_constraints :: proc(
	fb: ^Factor_Build,
	res_cons: []Resolved_Cons,
	choice_nodes: ^[dynamic]Choice_Node,
	add_choice: proc(fb: ^Factor_Build, list: ^[dynamic]Choice_Node, node: rules.Node_Index, scope: i32, bit: u64, site: []tape.Step),
) -> bool {
	b, d, arena := fb.b, fb.d, fb.arena
	res_parts := u64(0)
	for rc in res_cons { res_parts |= u64(1) << rc.part }
	for pm := res_parts; pm != 0; pm &= pm - 1 {
		p := int(intrinsics.count_trailing_zeros(pm))
		bit := u64(1) << uint(p)
		val_idx, val_n, key_idx, key_n := -1, 0, -1, 0
		for rc, ri in res_cons {
			if int(rc.part) != p { continue }
			if rc.is_keys {
				key_idx, key_n = ri, key_n + 1
			} else {
				val_idx, val_n = ri, val_n + 1
			}
		}
		if val_n == 1 && key_n == 1 {
			vc, kc := res_cons[val_idx], res_cons[key_idx]
			vn, kn := &d.nodes[vc.end_node], &d.nodes[kc.end_node]
			sv_h := b.scope
			b.scope = vc.scope
			v_holds := holds(b, d, vc.end_node)
			b.scope = sv_h
			if !v_holds && vc.scope == kc.scope && .Object in vn.kinds && !vn.has_enum && vn.const_of == nil && vn.unevaluated_properties == nil && vn.unevaluated_items == nil && (vn.object < 0 || d.objects[vn.object].keys == rules.NONE) && (len(d.anchors) == 0 || vn.resource == kn.resource) {
				new_o := d.objects[vn.object] if vn.object >= 0 else rules.Object{additional = rules.NONE, keys = rules.NONE}
				new_o.keys = d.objects[kn.object].keys
				new_o_idx := i32(len(d.objects))
				new_vn := vn^
				new_vn.object = new_o_idx
				new_v_idx := rules.Node_Index(len(d.nodes))
				if !push_checked(b, &d.objects, new_o) || !push_checked(b, &d.nodes, new_vn) { return false }
				ks, kserr := make([]tape.Step, len(kc.site) + 1, arena)
				if kserr != nil {
					refuse_plan(b, .No_Memory)
					return false
				}
				copy(ks, kc.site)
				ks[len(kc.site)] = tape.Name("propertyNames")
				if !put_checked(b, &b.keys_sites, new_v_idx, ks) { return false }
				add_choice(fb, choice_nodes, new_v_idx, vc.scope, bit, vc.site)
				continue
			}
		}
		for rc in res_cons {
			if int(rc.part) == p {
				add_choice(fb, choice_nodes, rc.end_node, rc.scope, bit, rc.site)
			}
		}
	}
	return true
}

@(private = "file")
is_keys_only_node :: proc(b: ^Builder, d: ^rules.Description, arena: runtime.Allocator, end_node: rules.Node_Index) -> bool {
	if holds(b, d, end_node) { return false }
	n := &d.nodes[end_node]
	if n.kinds != rules.EVERY_KIND || n.rules != {} || n.has_enum || n.const_of != nil || n.array >= 0 || n.object < 0 || n.attributes > 0 {
		return false
	}
	o := &d.objects[n.object]
	if len(o.members) > 0 || len(o.patterns) > 0 || o.additional != rules.NONE || len(o.dependents) > 0 || o.keys == rules.NONE {
		return false
	}
	sv := b.scope
	k_end := resolve_end(b, d, o.keys)
	k_ok := k_end != rules.NONE && !holds(b, d, k_end)
	b.scope = sv
	return k_ok
}

@(private)
const_member_node :: proc(b: ^Builder, d: ^rules.Description, tables: runtime.Allocator, val: rules.Value) -> rules.Node_Index {
	k := rules.value_kind(val)
	idx := rules.Node_Index(len(d.nodes))
	if k != .Array && k != .Object {
		ev, err := make([]rules.Value, 1, tables)
		if err != nil {
			refuse_plan(b, .No_Memory)
			return rules.NONE
		}
		ev[0] = val
		n := rules.Node{kinds = rules.EVERY_KIND, has_enum = true, enum_of = ev, array = -1, object = -1}
		return idx if push_checked(b, &d.nodes, n) else rules.NONE
	}
	n := rules.Node{kinds = rules.EVERY_KIND, const_of = val, array = -1, object = -1}
	return idx if push_checked(b, &d.nodes, n) else rules.NONE
}

@(private = "file")
enum_keys_fit_kinds :: proc "contextless" (l: ^rules.Leaf) -> bool {
	if l.kinds == rules.EVERY_KIND { return true }
	for k in l.enum_keys {
		if len(k) == 0 { return false }
		switch k[0] {
		case 's':      if .String not_in l.kinds { return false }
		case 'b':      if .Bytes not_in l.kinds { return false }
		case 't', 'f': if .Bool not_in l.kinds { return false }
		case 'z':      if .Null not_in l.kinds { return false }
		case 'n':      if .Number not_in l.kinds { return false }
		case:          return false
		}
	}
	return true
}

@(private = "file")
build_factor_table :: proc(b: ^Builder, arena: runtime.Allocator, entries: []Disc_Entry, all_parts: u64) -> ^Factor_Table {
	uniq := make([dynamic]string, b.member)
	by_key: map[string]u64
	use_map := len(entries) > 16
	if use_map {
		by_key = make(map[string]u64, 0, b.member)
		for e in entries {
			_, slot, inserted, merr := map_entry(&by_key, e.key)
			if merr != nil {
				refuse_plan(b, .No_Memory)
				return nil
			}
			if inserted && !push_checked(b, &uniq, e.key) { return nil }
			slot^ |= u64(1) << e.part
		}
	} else {
		for e in entries {
			if !slice.contains(uniq[:], e.key) && !push_checked(b, &uniq, e.key) { return nil }
		}
	}
	rules.enum_sort(uniq[:])
	keys, kerr := make([]string, len(uniq), arena)
	parts, perr := make([]u64, len(uniq), arena)
	tbl, terr := new(Factor_Table, arena)
	if kerr != nil || perr != nil || terr != nil {
		refuse_plan(b, .No_Memory)
		return nil
	}
	copy(keys, uniq[:])
	if use_map {
		for k, i in keys { parts[i] = by_key[k] }
	} else {
		for e in entries {
			for k, i in keys {
				if k == e.key {
					parts[i] |= u64(1) << e.part
					break
				}
			}
		}
	}
	tbl^ = {keys = keys, parts = parts, all = all_parts}
	return tbl
}
